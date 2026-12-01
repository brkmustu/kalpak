# Contributing to Kalpak

Thank you for your interest in contributing to **Kalpak**! We welcome bug reports, benchmarks, and pull requests.

## Getting Started

1. **Fork** the repository on GitHub.
2. **Clone** your fork locally:
   ```bash
   git clone https://github.com/YOUR_USERNAME/kalpak.git
   cd kalpak
   ```
3. **Install dependencies**:
   ```bash
   shards install
   ```

## Running Tests

Before submitting a pull request, ensure all tests pass in both single-worker and multi-worker modes:

```bash
crystal spec
KEMAL_SPEC_WORKERS=4 crystal spec
```

## Code Style

Kalpak follows the standard Crystal code style. Format your code before committing:

```bash
crystal tool format
```

## Quality Checks (Before Opening PR)

Run formatting, lint, tests, and allocation checks:

```bash
crystal tool format --check
bin/ameba
KEMAL_SPEC_WORKERS=4 crystal spec
```

For performance changes, include before/after numbers from [`benchmarks/alloc_profile.cr`](benchmarks/alloc_profile.cr).

## Submitting a Pull Request

1. Create a new branch for your feature or bug fix:
   ```bash
   git checkout -b my-new-feature
   ```
2. Commit your changes with descriptive commit messages.
3. Push your branch to your fork:
   ```bash
   git push origin my-new-feature
   ```
4. Open a **Pull Request** on GitHub and link any relevant issues or benchmark results.

### Pull Request Checklist

- [ ] Code is formatted with `crystal tool format`
- [ ] Lint checks pass (`bin/ameba`)
- [ ] Specs pass (`crystal spec` and `KEMAL_SPEC_WORKERS=4 crystal spec`)
- [ ] New behavior is covered by specs
- [ ] Benchmarks verified if touching a hot path

## Reporting Security Vulnerabilities

Please do **not** open a public GitHub issue for security vulnerabilities.
See our [Security Policy](SECURITY.md) for how to report them privately.
