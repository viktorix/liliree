# Moon+ backup fixtures

These fixtures contain invented data. Python's `sqlite3` and `zipfile` modules
created the database and packed the numbered tags using the observed backup layout.

- `invented.mrpro` has a UTF-8 manifest, a Deflate-compressed SQLite catalog with
  `books`, `tmpbooks` and `notes`, and a stored Android preferences XML file with
  invented position strings. The catalog includes duplicate names in different
  directories, a catalog row repeated in the temporary table, and a note-only book.
- `missing-catalog.mrpro` has a CRLF manifest and an unrelated preference entry.

All paths, books, annotations and positions were written from scratch.
