'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, '..', 'MaterialSkin',
    'HTML', 'material', 'html', 'js', 'browse-page.js'), 'utf8');
const method = source.match(/^        luceTrackListLayout\(\) \{[\s\S]*?^        \},/m);
assert.ok(method, 'Luce-Graphite layout selector is present');

const ALBUM = 1;
const REMOTE_PLAYLIST = 4;

function showLayout(type, {theme = 'user:dark/Luce-Graphite', party = false} = {}) {
    const selectLayout = vm.runInNewContext('({' + method[0] + '}).luceTrackListLayout', {
        STD_ITEM_ALBUM: ALBUM,
        STD_ITEM_ONLINE_ALBUM: 2,
        STD_ITEM_PLAYLIST: 3,
        STD_ITEM_REMOTE_PLAYLIST: REMOTE_PLAYLIST,
        LMS_KIOSK_MODE: false,
        queryParams: {party}
    });
    return selectLayout.call({
        $store: {state: {theme}},
        current: {stdItem: type},
        currentImage: type === ALBUM ? '/cover.jpg' : undefined,
        history: [{}],
        tall: 1,
        searchActive: false,
        selection: new Set()
    });
}

test('Luce-Graphite opens albums with Material’s global page options', () => {
    assert.equal(showLayout(ALBUM), true);
});

test('Luce-Graphite opens remote playlists without cover art', () => {
    assert.equal(showLayout(REMOTE_PLAYLIST), true);
});

test('party mode and the standard dark theme use Material’s normal layout', () => {
    assert.equal(showLayout(ALBUM, {party: true}), false);
    assert.equal(showLayout(ALBUM, {theme: 'dark'}), false);
});
