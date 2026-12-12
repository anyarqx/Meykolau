# Working on Meykolau

Keep this embedding independent. Use D for the public API and a narrow C++ boundary for Luau. Preserve protected calls, explicit ownership and owner-thread cancellation. Prefer correctness, predictable cost and developer productivity. Maintain only current code, contracts, executable tests and benchmarks. Keep results outside the repository. Leave version control and administration to the maintainer.

Use `python3 tools/dev.py native` for consumer archives. Use `bootstrap` to install development tools, `verify` for both profiles and editor checks, `sanitize` for native Linux checks, or `bench` for current costs.
