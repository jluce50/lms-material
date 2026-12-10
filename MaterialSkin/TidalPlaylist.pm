package Plugins::MaterialSkin::TidalPlaylist;

use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use File::Spec;
use File::Temp qw(tempfile);
use HTTP::Request;
use JSON::XS qw(encode_json decode_json);
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Cache;
use Slim::Utils::Timers;
use URI;
use URI::Escape qw(uri_escape_utf8);

my $api = 'https://openapi.tidal.com';
my $mime = 'application/vnd.api+json';
my $client = '6Ul5wzXwZ20hu1RS';
my @waitingForRefresh;
my %moving;
my %recent;

# Update existing playlist rows so duplicate tracks and their local metadata
# are preserved. A membership mismatch belongs to the normal library importer.
sub _syncLocalOrder {
    my ($id, $before, $after, $started) = @_;
    return if Slim::Music::Import->stillScanning();
    my $cache = Slim::Utils::Cache->new;
    my $scan = $cache->get('tidal_library_last_scan') || return;
    my @old = map { $_->{id} } @$before;
    my $url = "tidal://playlist:$id";
    my $db = Slim::Schema->dbh;
    my $ok = eval {
        Slim::Schema->txn_do(sub {
            my ($playlist) = $db->selectrow_array('SELECT id FROM tracks WHERE url = ?', undef, $url);
            die 'playlist is not imported' unless $playlist;
            my $rows = $db->selectall_arrayref(
                'SELECT id, track FROM playlist_track WHERE playlist = ? ORDER BY position', undef, $playlist);
            die 'playlist membership differs' unless @$rows == @old;
            my %rowFor;
            for my $index (0 .. $#old) {
                die 'playlist order differs' unless $rows->[$index][1] =~ m{\Atidal://\Q$old[$index]\E(?:\.[^/]+)?\z};
                $rowFor{$before->[$index]{entry}} = $rows->[$index][0];
            }
            my $update = $db->prepare('UPDATE playlist_track SET position = ? WHERE id = ?');
            for my $position (0 .. $#$after) {
                $update->execute($position, delete $rowFor{$after->[$position]{entry}});
            }
            my $delete = $db->prepare('DELETE FROM playlist_track WHERE id = ?');
            $delete->execute($_) for values %rowFor;
        });
        1;
    };
    return unless $ok;
    $cache->set("material_tidal_local_order_$id", {
        scan => $scan, start => $started, saved => time(), revision => _revision($after),
    }, 86400);
    return 1;
}

# Recheck the exact entry revision before letting the importer skip a scan.
sub verifyLocalRevision {
    my ($id, $revision, $callback) = @_;
    _token(sub {
        my ($token) = @_;
        return $callback->(0) unless $token;
        _snapshot({ Accept => $mime, Authorization => 'Bearer ' . $token },
            "/v2/playlists/$id/relationships/items", sub {
                $callback->(defined $_[1] && $_[1] eq $revision);
            });
    });
}

sub _http {
    my ($method, $url, $headers, $body, $callback) = @_;
    my $request = HTTP::Request->new($method => $url);
    my $http = Slim::Networking::SimpleAsyncHTTP->new(
        sub {
            my $response = shift;
            my $decoded = eval { decode_json($response->content) };
            $callback->($response->code, $decoded, $response->headers->header('Retry-After'));
        },
        sub {
            my (undef, undef, $response) = @_;
            $callback->($response ? ($response->code, undef, $response->header('Retry-After')) : (0));
        },
        { request => $request, timeout => 10, maxRedirect => 0 }
    );
    $http->get($url, %$headers, defined($body) ? ($body) : ());
}

sub _token {
    my ($callback) = @_;
    return $callback->() unless $ENV{LOCALAPPDATA};
    my $folder = File::Spec->catdir($ENV{LOCALAPPDATA}, 'LuceNet', 'TidalPlaylistEditor');
    my $path = File::Spec->catfile($folder, 'token.json');
    open my $file, '<:raw', $path or return $callback->();
    my $saved = eval { local $/; decode_json(<$file>) };
    close $file;
    return $callback->() unless ref($saved) eq 'HASH';
    if ($saved->{access_token} && ($saved->{expires_at} || 0) > time() + 60) {
        return $callback->($saved->{access_token});
    }
    return $callback->() unless $saved->{refresh_token};
    push @waitingForRefresh, $callback;
    return if @waitingForRefresh > 1;
    my $body = 'grant_type=refresh_token&client_id=' . $client
        . '&refresh_token=' . uri_escape_utf8($saved->{refresh_token});
    _http('POST', 'https://auth.tidal.com/v1/oauth2/token',
        { 'Content-Type' => 'application/x-www-form-urlencoded' }, $body, sub {
            my ($status, $token) = @_;
            my $access;
            if ($status == 200 && ref($token) eq 'HASH' && $token->{access_token} && $token->{expires_in}) {
                $token->{refresh_token} ||= $saved->{refresh_token};
                $token->{expires_at} = time() + $token->{expires_in};
                my $temporary;
                my $stored = eval {
                    my $out;
                    ($out, $temporary) = tempfile('token-XXXXXX', DIR => $folder);
                    binmode $out;
                    print {$out} encode_json($token) or die 'write';
                    close $out or die 'close';
                    rename($temporary, $path) or die 'replace';
                    1;
                };
                unlink $temporary if !$stored && defined $temporary;
                $access = $token->{access_token} if $stored;
            }
            my @callbacks = splice @waitingForRefresh;
            $_->($access) for @callbacks;
        });
}

sub _entryId {
    return defined($_[0]) && $_[0] =~ /\A[A-Za-z0-9_-]{1,36}\z/;
}

sub browse {
    my ($request) = @_;
    my $itemId = $request->getParam('item_id') || '';
    if ($itemId =~ /\A([a-f0-9]{8})(?:\.\d+)*\z/i) {
        my $feed = Slim::Utils::Cache->new->get('xmlbrowser_' . $1);
        return $request->setStatusBadParams() unless ref($feed) eq 'HASH' && $feed->{materialTidalPlaylist};
        return Slim::Control::XMLBrowser::cliQuery('material-tidal', $feed, $request);
    }

    my $id = $request->getParam('id') || '';
    return $request->setStatusBadParams() unless $id =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i;
    return $request->setStatusBadParams() unless Plugins::TIDAL::Plugin->can('getAPIHandler');
    if ($request->getParam('refresh')) {
        Slim::Utils::Cache->new->set('tidal_playlist_refresh_' . $id, 86400);
        $request->deleteParam('refresh');
    }
    Slim::Control::XMLBrowser::cliQuery('material-tidal', sub {
        my ($client, $callback) = @_;
        my $tidal = Plugins::TIDAL::Plugin::getAPIHandler($client);
        $tidal->playlist(sub {
            my ($tracks) = @_;
            my @items = map { Plugins::TIDAL::Plugin::_renderItem($client, $_) } @{$tracks || []};
            $callback->({ items => \@items, materialTidalPlaylist => $id });
        }, $id);
    }, $request);
}

sub _revision {
    return sha256_hex(join ',', map { $_->{entry} } @{$_[0]});
}

sub _retryRateLimit {
    my ($method, $url, $headers, $payload, $deadline, $attempt, $callback) = @_;
    _http($method, $url, $headers, $payload, sub {
        my ($status, $body, $retryAfter) = @_;
        my $delay = defined($retryAfter) && $retryAfter =~ /\A\d+\z/ && $retryAfter > 0
            ? $retryAfter : 2 ** $attempt;
        if ($status == 429 && $attempt < 5 && time() + $delay < $deadline) {
            return Slim::Utils::Timers::setTimer(undef, time() + $delay, sub {
                _retryRateLimit($method, $url, $headers, $payload, $deadline, $attempt + 1, $callback);
            });
        }
        $callback->($status, $body);
    });
}

sub _snapshot {
    my ($headers, $path, $callback) = @_;
    my (@entries, %seenPage, %seenEntry);
    my $deadline = time() + 65;
    my $read;
    $read = sub {
        my ($url) = @_;
        my $fail = sub { undef $read; $callback->(); };
        return $fail->() if $seenPage{$url}++ || keys(%seenPage) > 600 || time() >= $deadline;
        _retryRateLimit('GET', $url, $headers, undef, $deadline, 1, sub {
            my ($status, $body) = @_;
            return $fail->() unless $status == 200 && ref($body->{data}) eq 'ARRAY';
            for my $row (@{$body->{data}}) {
                my $entry = $row->{meta}->{itemId};
                return $fail->() unless _entryId($entry) && !$seenEntry{$entry}++
                    && $row->{id} =~ /\A[0-9]+\z/ && $row->{type} =~ /\A(?:tracks|videos)\z/;
                push @entries, { id => "$row->{id}", type => $row->{type}, entry => $entry };
            }
            if (my $next = $body->{links}->{next}) {
                return $fail->() if ref $next;
                my $uri = URI->new_abs($next, $url);
                # Some TIDAL links omit the API version prefix.
                $uri->path('/v2' . $uri->path) if $uri->path =~ m{\A/playlists/};
                return $fail->() unless $uri->scheme eq 'https' && $uri->authority eq 'openapi.tidal.com'
                    && $uri->path eq $path && !$uri->fragment;
                return $read->("$uri");
            }
            undef $read;
            $callback->(\@entries, _revision(\@entries));
        });
    };
    $read->($api . $path);
}

sub _owned {
    my ($id, $headers, $callback) = @_;
    _http('GET', "$api/v2/users/me", $headers, undef, sub {
        my ($status, $user) = @_;
        return $callback->('unavailable') unless $status == 200 && $user->{data}->{id};
        _http('GET', "$api/v2/playlists/$id/relationships/owners", $headers, undef, sub {
            my ($status, $owners) = @_;
            return $callback->('unavailable') unless $status == 200 && ref($owners->{data}) eq 'ARRAY';
            my $owns = grep { $_->{type} eq 'users' && $_->{id} eq $user->{data}->{id} } @{$owners->{data}};
            $callback->($owns ? 'ok' : 'forbidden');
        });
    });
}

sub command {
    my ($request, $edit) = @_;
    my $remove = $edit == 2;
    my $id = lc($request->getParam('_playlist') || '');
    my $from = $request->getParam('_entry') || '';
    my $before = $request->getParam('_before') || '';
    my $revision = $request->getParam('_revision') || '';
    unless ($id =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
        && (!$edit || (_entryId($from) && $revision =~ /\A[0-9a-f]{64}\z/
            && ($remove || (($before eq 'end' || _entryId($before)) && $from ne $before))))) {
        return $request->setStatusBadParams();
    }
    if ($edit && $moving{$id}) {
        $request->addResult('status', 'busy');
        return $request->setStatusDone();
    }
    $moving{$id} = 1 if $edit;
    $request->setStatusProcessing();
    my $finish = sub {
        my ($status) = @_;
        delete $moving{$id} if $edit;
        $request->addResult('status', $status);
        $request->setStatusDone();
    };
    delete @recent{grep { $recent{$_}->{expires} < time() } keys %recent};
    my $show = sub {
        my ($entries, $latest) = @_;
        $request->addResult('entries', $entries);
        $request->addResult('revision', $latest);
        if ($request->getParam('audit')) {
            my $local = Slim::Utils::Cache->new->get("material_tidal_local_order_$id");
            $request->addResult('local_sync', $local) if $local;
        }
        $finish->('ok');
    };
    if (!$edit && (my $cached = $recent{$id})) {
        return $show->($cached->{entries}, $cached->{revision});
    }
    _token(sub {
        my ($token) = @_;
        return $finish->('authorization') unless $token;
        my $headers = { Accept => $mime, Authorization => 'Bearer ' . $token };
        my $path = "/v2/playlists/$id/relationships/items";
        _owned($id, $headers, sub {
            my ($ownership) = @_;
            return $finish->($ownership) unless $ownership eq 'ok';
            _snapshot($headers, $path, sub {
                my ($entries, $latest) = @_;
                return $finish->('unavailable') unless $entries;
                $recent{$id} = { entries => $entries, revision => $latest, expires => time() + 20 };
                if (!$edit) {
                    return $show->($entries, $latest);
                }
                my %entries = map { $_->{entry} => $_ } @$entries;
                return $finish->('changed') if $latest ne $revision || !$entries{$from}
                    || (!$remove && $before ne 'end' && !$entries{$before});
                my $row = $entries{$from};
                my $payload = { data => [{ id => $row->{id}, type => $row->{type}, meta => { itemId => $from } }] };
                $payload->{meta} = { positionBefore => $before } if !$remove && $before ne 'end';
                my $started = time();
                _retryRateLimit($remove ? 'DELETE' : 'PATCH', $api . $path, { %$headers, 'Content-Type' => $mime },
                    encode_json($payload), time() + 12, 1, sub {
                    my ($status) = @_;
                    # An interrupted response can still mean TIDAL committed the write.
                    Slim::Utils::Cache->new->set('tidal_playlist_refresh_' . $id, 86400);
                    delete $recent{$id};
                    if ($status == 200 || $status == 204) {
                        my @updated;
                        for my $entry (@$entries) {
                            push @updated, $row if !$remove && $entry->{entry} eq $before;
                            push @updated, $entry unless $entry->{entry} eq $from;
                        }
                        push @updated, $row if !$remove && $before eq 'end';
                        $recent{$id} = { entries => \@updated, revision => _revision(\@updated), expires => time() + 20 };
                        $request->addResult('local_order_updated', _syncLocalOrder($id, $entries, \@updated, $started) ? 1 : 0);
                        return $finish->('ok');
                    }
                    $finish->($status == 403 ? 'forbidden' : 'unavailable');
                });
            });
        });
    });
}

1;
