# AGENTS.md

kutils is four read-only Kubernetes CLIs in Go: `kgc` (containers and restart reasons), `kgpv` (PersistentVolumes), `ksd` (decoded Secrets) and `kgn` (node capacity and health). `README.md` documents their behavior and flags.

## Commands

Run `just` to list every recipe. The ones you need most:

- `just build`: build all tools into `./bin`
- `go test ./cmd/kgc -run TestName`: run one test
- `just fix`: fix lint issues and format
- `just check`: format, vet, lint, test and scan for vulnerabilities; run it before you finish
- `just e2e`: run every tool against a throwaway kind cluster (needs docker, kind, kubectl and jq); run it when you change what a tool reads from the cluster or prints

## Code

- Each tool is one self-contained `cmd/<tool>/main.go`. There is no shared package, and helpers are duplicated on purpose. When you change common behavior (kubeconfig loading, completions, version handling), check whether the other tools need the same change.
- Use the standard `flag` package, not cobra or pflag.
- A new or changed flag also goes in the tool's help text (`kgpv` has only the flag descriptions), both scripts in `printCompletions` (bash and zsh), and `README.md`.
- In `ksd` and `kgn`, completion scripts call a hidden `__complete` subcommand for names from the cluster. Keep it working when you change argument parsing.
- `ksd` and `kgn` turn colors off when piped. `kgc` and `kgpv` always print them, so strip ANSI codes before matching their output.

## Tests

- Unit tests must not need a cluster. Use the client-go fake clientset or `httptest`, as `ksd` and `kgn` do.
- When a tool's behavior against a cluster changes, add a check to `e2e/run.sh`, with any new objects in `e2e/fixtures.yaml`.
- To try a tool on a real API server, use the kind cluster. Don't use the current kubectl context unless asked: `ksd` prints secret values.

## Handing off a change

- Run `just build` after each code change, so `./bin` matches the code. If it fails, say so, and don't present an older binary as containing the change.
- End with the build result and a command for each changed tool that shows the new behavior, such as `./bin/kgn -o wide`.

## Pull requests and releases

- `main` only accepts pull requests, and `CI OK` must pass. Use Conventional Commits (`fix:`, `feat:`, `ci:`).
- Never edit `VERSION`, create tags or edit the formulas in `jessegoodier/homebrew-kutils` for a release. The Release workflow does all three, and a weekly workflow starts it when only dependencies changed.
- Renovate handles dependency updates, so don't mix them into other changes. When it bumps kind, update the `kindest/node` images in `ci.yml` by hand to ones published for that kind release.

### Adding a tool

Besides `cmd/<tool>/`, add it to:

- `tools` in `justfile`
- the build, package, upload and formula steps in `.github/workflows/release.yml`
- both `for tool in` loops in `e2e/run.sh`, plus checks of its own
- `README.md` and `.gitignore`
- a new formula in `jessegoodier/homebrew-kutils`; the release job skips tools that have none
