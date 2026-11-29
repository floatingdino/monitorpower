Vendored copy of libASPL

- Upstream: https://github.com/gavv/libASPL
- Release tag: v3.1.2 (published 2025-04-14)
- Commit: 47f688ed6bb637ab8b7f4b36864734b2b1f69b6b
- Source archive: https://github.com/gavv/libASPL/archive/refs/tags/v3.1.2.tar.gz
- Archive SHA-256: 428f1ed5cecea725ac4e2db3ab65889a72d133cff8d23ac21b07bf6e2f0561e4
- Licence: MIT (LICENSE). Contains code derived from Apple sample code under the
  Apple MIT-style licences in LICENSE.apple2012 and LICENSE.apple2020. All three
  notices must ship with any binary distribution (see docs/driver.md).
- Fetched and licence checked: 2026-11-29.

Copied unmodified: include/, src/ (incl. the pre-generated *.g.cpp files, so Python/Jinja
are not needed), scripts/ (generators, kept for reference only), LICENSE*, README.md,
AUTHORS.md, CHANGES.md. Not copied: upstream CMakeLists.txt/Makefile (we compile the sources
directly from Driver/CMakeLists.txt; upstream's needs a git checkout to derive its version),
tests, examples, docs.

To update: download a new tag, replace these directories, update this file and re-run
Driver/build.sh (which also runs the tests).
