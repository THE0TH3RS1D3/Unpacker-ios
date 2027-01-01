# Unpacker (iOS 16+)
1. Put these files in a new GitHub repo (include the hidden .github folder).
2. Actions tab → Build IPA → Run workflow.
3. Download the Unpacker-ipa artifact and sideload it with AltStore or Sideloadly.

Extracts zip, 7z, rar (incl. password and split). Creates zip/7z only.
Not supported: old-style .z01 + .zip spanned archives.
The engine is 7-Zip (LGPL, with the unRAR restriction for RAR code).

PAR2: verify, repair and create (select data files and .par2 files together).
