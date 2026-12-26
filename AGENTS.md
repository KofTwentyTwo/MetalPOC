# MetalPOC

Level: Everything

Read [CONTRIBUTING.md](CONTRIBUTING.md) before changing this repository.

Use `KofTwentyTwo/standards` on `main` at `~/.local/share/standards`. For a fresh copy, run `git clone --depth 1 --branch main git@git.kof22.com:KofTwentyTwo/standards.git ../kof-standards` in bash.
Read `CORE.md`, `practice/agents.md`, `code/README.md` and `practice/changes.md`. For the files you change, see `code/cpp.md`, `code/swift.md`.

## Commands

```bash
xcodegen generate && xcodebuild -project MetalPOC.xcodeproj -scheme MetalPOC -configuration Release build
```

## Map

`project.yml` defines the Xcode project. `Sources/` contains the transparent Metal display.

## Traps

Regenerate the project from the spec on macOS. Inspect transparency and animation on a Metal device.

## Differences

None.
