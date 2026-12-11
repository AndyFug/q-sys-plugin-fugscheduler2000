# FugScheduler 2000 Build Workflow

FugScheduler pins the shared compiler and FugUi at `vendor/fug-plugin-framework/`. No parent workspace is required. Initialise the dependency after cloning if you didn't clone recursively:

```bash
git submodule update --init --recursive
```

Run from the plugin root with Python 3.11+:

```bash
python3 vendor/fug-plugin-framework/tools/compile_plugin.py build
```

`fug-plugin.toml` selects `src/plugin.lua` and generates `FugScheduler2000.qplug`. The **Compile FugScheduler2000.qplug (Fug framework)** VS Code task runs the same command.

## Build numbers, versions and deployment

```bash
# Number a distinct build; only src/info.lua is stamped.
python3 vendor/fug-plugin-framework/tools/compile_plugin.py build --new-build
# Preview a future patch target without changing any files.
python3 vendor/fug-plugin-framework/tools/compile_plugin.py version bump patch --dry-run
# Deploy the current build without renumbering, when explicitly requested.
python3 vendor/fug-plugin-framework/tools/compile_plugin.py build --deploy
```

Scheduler uses `PluginInfo` for its About-page date; when running raw `runtime.lua` through `SchedulerRuntimeProvider`, missing metadata displays `Unknown` rather than a duplicated timestamp. Confirm the date in Designer when validating injected runtime code.

See [the pinned framework build guide](vendor/fug-plugin-framework/BUILD.md) for explicit version setting, numbered deployment, directory overrides and official compiler validation.
