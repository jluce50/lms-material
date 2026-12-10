# TIDAL single-playlist sync

Material Skin can update a TIDAL playlist already imported into the Lyrion library after a confirmed move or removal. This companion patch lets the TIDAL importer recognize a verified single-playlist update before requesting an online-library rescan.

Apply the companion patch to Importer.pm in the root of the TIDAL 1.11.1 plugin. Verify that the patch applies cleanly to the installed version and keep a backup of the original file. Restart Lyrion after deploying the Material Skin changes and the patched importer.

The poll verifies collection membership and the exact TIDAL entry revision. The standard importer handles changes that cannot be attributed to the locally updated playlist. A TIDAL plugin update can replace the patched file.

The original Importer.pm has SHA-256 e0e8181d4a724942f25af492e88f17313e592f7f1e56b286078b54f75675da60.
