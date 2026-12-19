# AGENTS.md

helios-provisioning provisions Helios devices from a separate computer: the SoftHSM2 token,
`helios.toml`, the registration with the bootstrap service (helios-cloud), and the first-boot
media (the scanner's USB drive, the boards' SD cards). `README.md` describes each script. The
design is LLD 1, section 4.9, in Notion; open work is the Notion database "Helios Tasks".

## Rules

- Never commit provisioning records (`provisioned/`), PINs, passwords, tokens, private keys or
  certificates, the licensed Roobert TW Bold font, the scanner's diagnostic dumps, INIT's vendor
  software, or downloaded packages. `.gitignore` covers them and CI refuses them; check `git
  status` before every commit anyway.
- Never print or log PINs, passwords or private keys, or pass them as command-line arguments
  (files and stdin only).
- Conventional Commits for every commit and PR title; squash merges; branch first.
- Ask the owner before changing repository settings, deploying helios-cloud, or writing to the
  scanner's root filesystem.
- Scripts are POSIX sh or bash and pass `shellcheck -x`.
- `scanner/autorun.sh` reaches the scanner only when it's copied to the scanner's USB drive, with
  the owner's OK (the workspace `AGENTS.md` has the steps). Keep it working with older Helios
  builds on the drive: set up units only when the Helios there supports them (as the power units
  check for `helios power-apply`).
