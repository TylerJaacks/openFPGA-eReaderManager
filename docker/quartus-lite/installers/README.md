# Quartus installers go here

Put Altera's Linux installer files for Quartus Prime Lite in this folder, then build
`docker/quartus-lite/Dockerfile`:

- `QuartusLiteSetup-<version>-linux.run`
- `cyclonev-<version>.qdz`

They come from <https://www.altera.com/downloads> (Quartus Prime Lite Edition, Linux,
individual files), which needs a free Altera account.

Everything in this folder except this README is ignored by git. Don't commit the
installers: they are gigabytes in size and covered by Altera's license terms.
