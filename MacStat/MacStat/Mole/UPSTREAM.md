# Bundled Mole cleanup engine

Source: https://github.com/tw93/Mole
Revision: 85162c24071d98560749e5c0a192876a252d7733
Snapshot date: 2026-10-31
License: GNU GPL version 3, included verbatim in LICENSE.

The bin/ and lib/ directories are unmodified upstream shell source, included
with their license and README. The bundled source is the executable program;
no compiled Mole code is distributed. MacStat invokes bin/clean.sh as a
separate process. Go-based analysis and monitoring tools are not bundled.

MacStat runs previews with --dry-run and MOLE_DRY_RUN=1. Actual cleanup is only
started after the user reviews a completed preview and explicitly confirms,
then runs interactively in Terminal with Mole's own prompts.
