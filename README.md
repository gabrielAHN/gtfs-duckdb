# GTFS DuckDB

This repository is based on https://github.com/duckdb/extension-template, check it out if you want to build and ship your own DuckDB extension.

---

`gtfs` adds GTFS transit functions to DuckDB: stop/pathway/route normalization, station and route analysis, pathway shortest paths, trip editing, route-shape lane geometry and feed validation. It is used by [GTFS Viz](https://github.com/gabrielAHN/gtfs-viz) in the browser (DuckDB-WASM) and by the [GTFS Tools](https://github.com/gabrielAHN/gtfs-tools) CLI.

```sql
INSTALL gtfs FROM community;
LOAD gtfs;
SELECT route_type_to_name(3);  -- Bus
```

`LOAD` only registers functions. Datasets are managed explicitly:

```sql
PRAGMA gtfs_import('feed');          -- read a GTFS folder and build every table
PRAGMA gtfs_refresh;                 -- rebuild after edits, keeping pending edits
```

`gtfs_import` requires `stops.txt`, turns missing optional files into empty tables and keeps pending edits when a feed is imported again. Pass `''` to read files from the working directory or, in DuckDB-WASM, files registered by name. The lower-level steps it runs are also available: `gtfs_prepare` (edit tables), `gtfs_normalize_<table>` for raw `<table>_raw` staging tables, `gtfs_empty_<table>` and `gtfs_init` (views, materialized tables and indexes). Route-shape caches use `gtfs_prepare_route_cache`, `gtfs_reset_route_cache` and `gtfs_route_cache_version`. Spatial geometry functions need the `spatial` extension loaded. See the [docs](https://gtfs-viz-production-f1a4.up.railway.app/docs/gtfs-duckdb/usage/) and the [function reference](https://gtfs-viz-production-f1a4.up.railway.app/docs/gtfs-duckdb/functions/), where every example runs on a real feed, or [docs/functions.md](docs/functions.md).

`PRAGMA gtfs_validate('feed')` checks the files `gtfs_import` reads with the rules of the [MobilityData GTFS validator](https://github.com/MobilityData/gtfs-validator), ported to SQL, without importing the feed. `gtfs_validate_sql('feed')` returns the statements it runs, one row each, for running them one by one on large feeds. See [docs/validation.md](docs/validation.md).

The extension is in the [DuckDB community repository](https://duckdb.org/community_extensions/extensions/gtfs) (added in [duckdb/community-extensions#3494](https://github.com/duckdb/community-extensions/pull/3494)), so `INSTALL gtfs FROM community` works on DuckDB 2.0 with default signature checks. See [Releasing](#releasing).

## Layout

- `sql/*.sql`: function and lifecycle SQL, embedded at build time through `src/include/gtfs_sql.hpp.in`. `sql/validate_*.sql` holds the validation rules ([docs/validation-internals.md](docs/validation-internals.md)).
- `src/gtfs_extension.cpp`: registers macros in the system catalog and the lifecycle pragmas.
- `test/sql/gtfs.test`: SQLLogicTests run by `make test`.
- `test/test_*.py`, `test/*.mjs`: native, parity, lifecycle, staging and browser tests against built artifacts.
- `test/validation/`: small feeds for each validation rule with the official validator's notices, and the harness that compares them.
- `community/description.yml`: descriptor for the DuckDB community-extensions repository.
- `community/docs/function_descriptions.csv`: description, comment and example of every registered function, for the community extensions page.

## Building

Builds run locally with the template Makefile. No vcpkg dependencies are required.

```sh
git submodule update --init --recursive
GEN=ninja make            # build/release/duckdb, build/release/extension/gtfs/gtfs.duckdb_extension
make test                 # SQLLogicTests
make format-check         # needs clang-format 11, black 24, cmake-format
```

The main binaries are:

- `build/release/duckdb`: DuckDB shell with the extension linked in.
- `build/release/test/unittest`: DuckDB test runner.
- `build/release/extension/gtfs/gtfs.duckdb_extension`: the loadable binary.

### WASM

GTFS Viz uses DuckDB-WASM with DuckDB v1.4.3, so the browser artifacts are built against a separate v1.4.3 checkout using Emscripten 3.1.71:

```sh
EMSDK=/path/to/emsdk DUCKDB_WASM_SOURCE=/path/to/duckdb-v1.4.3 bash scripts/build-wasm.sh
```

This produces `build/wasm_eh` and `build/wasm_mvp` artifacts.

## Testing

```sh
npm ci && npx playwright install chromium    # browser test dependencies

DUCKDB_BIN=/path/to/duckdb-2.0.0 \
GTFS_EXTENSION="$PWD/build/release/extension/gtfs/gtfs.duckdb_extension" \
GTFS_DEPENDENCY_CACHE=/path/to/extension-cache \
python3 -m unittest discover -s test -p 'test_*.py' -v

npm run test:js
npm run test:wasm:unsigned
npm run test:wasm
```

`test/test_validation.py` compares the validation notices for every feed in `test/validation/feeds` with the official validator's. Without `GTFS_EXTENSION` it runs the SQL directly on stock DuckDB CLIs (v2.0.0 and v1.4.3, see `test/validation/harness.py`), so rules can be tested without building the extension.

`GTFS_DEPENDENCY_CACHE` must contain the `spatial` extension for the native engine. Parity tests compare against the test-only reference `test/fixtures/legacy-gtfs_sql.hpp.txt` (provenance in `test/fixtures/legacy-reference.md`).

Unsigned loading (`-unsigned`, `allowUnsignedExtensions`) is enabled only inside these test processes. The strict browser run (`npm run test:wasm`) currently fails on the DuckDB-WASM MVP bundle with `_setThrew is not defined`, which also reproduces without this extension.

To serve locally built artifacts as an extension repository for GTFS Viz development, see [docs/local-extension-repository.md](docs/local-extension-repository.md).

## Releasing

The current release is **1.0.2**. Each version is listed in [CHANGELOG.md](CHANGELOG.md).

GitHub Actions (`.github/workflows/MainDistributionPipeline.yml`) runs on pull requests, pushes to `main` and manual dispatch. It builds native binaries against DuckDB v2.0.0 and `wasm_eh`/`wasm_mvp` against DuckDB-WASM v1.4.3, runs the format checks and test suites, and uploads an unsigned development repository artifact. These artifacts are for testing only.

Each push to `main` also republishes the unsigned development repository as `gtfs-extension-repository.tar.gz` on the moving [`main-latest`](https://github.com/gabrielAHN/gtfs-duckdb/releases/tag/main-latest) pre-release. GTFS Viz's deploy downloads it, checks the WASM files against the SHA-256 sums in its `manifest.json` and serves them from its own `/extensions/` path; because the build is unsigned, GTFS Viz enables unsigned loading only in that deploy build.

Signed distribution goes through the [DuckDB community extensions](https://duckdb.org/community_extensions/documentation) repository, whose CI builds and signs every platform:

1. Merge to `main` and tag the merge commit `v1.0.2`, so built binaries report `v1.0.2` instead of a commit hash.
2. Copy the merged commit SHA into `community/description.yml` (`repo.ref`); `extension.version` is `1.0.2`.
3. Copy `community/docs/function_descriptions.csv` to `extensions/gtfs/docs/function_descriptions.csv` in the community repository. Its page generator joins that file on the function name to fill the description, comment and example of every function the page lists; a function missing from it shows NULL. `test/test_function_descriptions.py` fails when the file and the registered functions differ.
4. Open a pull request to `duckdb/community-extensions` that sets the same `ref` and `version` in `extensions/gtfs/description.yml` (1.0.2 added that file in [#3494](https://github.com/duckdb/community-extensions/pull/3494)) and adds the file from step 3.

Once it is merged and the community deploy has run, `INSTALL gtfs FROM community` installs the new version.

## Updating DuckDB

See [docs/UPDATING.md](docs/UPDATING.md).
