# Moon+ import fixtures

The backup fixtures contain invented data. Python's `sqlite3` and `zipfile` modules
created the database and packed the numbered tags using the observed backup layout.

- `invented.mrpro` has a UTF-8 manifest, a Deflate-compressed SQLite catalog with
  `books`, `tmpbooks` and `notes`, and a stored Android preferences XML file with
  invented position strings. The catalog includes duplicate names in different
  directories, a catalog row repeated in the temporary table, and a note-only book.
- `missing-catalog.mrpro` has a CRLF manifest and an unrelated preference entry.

All paths, books, annotations and positions were written from scratch.

- `progress-only.mrpro` has invented Android paths and preferences, including
  duplicate names, a malformed value and no catalog. AGPL-3.0-or-later with the
  repository's iOS exception, as are the two backup fixtures above.
- `Wonderland.epub` contains two short excerpts adapted from Lewis Carroll's
  *Alice's Adventures in Wonderland*, public domain in the United States.
  The fixture adds a minimal EPUB container, an encoded resource name and
  whitespace and entity cases for offset tests. [Project Gutenberg #11](https://www.gutenberg.org/ebooks/11)
- `Fixture.pdf` is an original three-page PDF with invented text, licensed
  AGPL-3.0-or-later with the repository's iOS exception.

## Private smoke run

Run from the repository root in a local macOS terminal. The directory should
contain `positions.md`, the sample EPUBs and the Moon+ `Cache` and `Backup`
folders. The test reads them locally and prints the resolved chapter, href and
excerpt to the terminal. Record only aggregate counts in a PR or issue.

```sh
LILIREE_MOON_SAMPLES=/path/to/private-samples \
  swift test --package-path Packages/MoonImport --filter PrivateMoonSmokeTests
```
