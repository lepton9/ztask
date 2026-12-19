# ztask

Task automation and workflow runner written in Zig.

## Features
- Event-driven task triggering (e.g. file changes)
- Dependency graph with cycle detection and parallel execution
- CLI and TUI dashboard
- Remote runners (agents connect to a manager over TCP)

Supported platforms: Linux, (Windows)

## Quickstart

```bash
zig build -Doptimize=ReleaseFast
./zig-out/bin/ztask --help
```

CLI help: `ztask --help`.
Help for specific sub-commands: `ztask <cmd> --help`.

## Task Files

Tasks are YAML files stored under `<data-dir>/tasks/` 
(e.g. `.ztask/tasks/example.yml`) by default.

More examples for task files can be found from [examples](./examples/).

New tasks can be created using `ztask new`, or existing tasks can be added with 
`ztask add`.

Tasks can have multiple jobs, and each job can consist of multiple steps. Jobs 
that do not have dependencies on other jobs can be executed in parallel. Within 
a job, steps are executed in sequence. Each step is a CLI command that is 
executed.

Task selection for task-specific commands can be performed using either the 
`--path` or `--id` options, which are mutually exclusive. Additionally, the path 
can be provided as a positional argument.

Example:

```yaml
name: "example" # Required name of the task
id: "123" # Optional ID for the task
cwd: "." # Current working directory

# Trigger
on:
  watch:
    path: "src"
    recursive: "true" # Watch all the directories recursively

jobs:
  build: # Job name
    steps:
      - command: "zig build"
  test:
    deps: [build]
    steps:
      - command: "zig fmt --check . src"
      - command: "zig build test"
```

### Running tasks

Added tasks can be ran using `ztask run` or from the TUI. Existing tasks can be 
seen using `ztask list` or in the TUI.

Multiple tasks can be run at once by providing multiple paths:
```bash
ztask run <task>... 
```

Tasks without a trigger run once and the command exits after all of them have 
finished. If any started task has a trigger, the command keeps running and 
exits only when interrupted.

Tasks can be executed in either normal mode or attach mode. In normal mode, the 
job outputs are piped to a log file, and the jobs run in the background. You can 
view the logs of task runs from the TUI. In attach mode, the attached job's 
outputs are inherited and displayed on the console. If the attached job is 
interactive, user input is also forwarded to the command. You can only attach to 
one job at a time, so `--attach` can only be used when running a single task.

You can attach to a job run with `--attach` option:
```bash
ztask run <task> --attach <job_name>
```
If the job name is not specified, the first job of the task will be selected by 
default.

The number of runners that can be active simultaneously can be set using the 
`--runners` option. This determines how many jobs can run in parallel using 
threads. By default, the maximum number of runners is set to 10.

### Triggers

If a task has a trigger, it is executed when the specified trigger event 
occurs. Without a trigger, the task executes immediately. A task with 
triggers does not run right away: the first run waits for the first trigger 
event.

A trigger can be:

- `watch: "src/main.zig"`
  - Watches for file or directory changes.
- `interval: "hh:mm:ss"`
  - Executes the task at specified intervals.
- `time: "hh:mm:ss"`
  - Executes the task at a certain time of the day (UTC).

#### Multiple triggers

Tasks can have multiple triggers. Each trigger key accepts either a single
value (as above) or a list of values. Triggers act independently: the task
runs when any of them fires.

```yaml
name: "multi trigger example"

on:
  watch:
    - "src"
    - path: "docs"
      recursive: true # Watch all the subdirectories recursively
  time:
    - "08:30:00" # Run every morning
    - "17:45:00" # ...and in the afternoon
  interval: "01:00:00" # ...and every hour

jobs:
  build:
    steps:
      - command: "zig build"
```

Watch trigger paths are resolved against the task `cwd` when it is set.

#### Temporary triggers on the CLI

The `ztask run` command can add triggers to the selected tasks without
editing the task file:

```bash
ztask run <task> --watch src --time "08:30:00"
```

- `--watch <PATH>` and `--watch-recursive <PATH>` add file watch triggers.
- `--time <TIME>` and `--interval <DURATION>` add time and interval
  triggers.

The triggers are appended to the task's own triggers and only apply to this
run. CLI watch paths are always resolved against the current working directory
of the invoking shell, even for tasks that define a `cwd`.

### Runners

Jobs can be executed either locally or on a remote runner via TCP. By default, 
they are all executed locally.

You can specify the runner using the `run_on` field inside a job.
For example `run_on: local` or `run_on: remote:<runner_name>`.

Target a remote runner from a job:

```yaml
name: "Remote example"
jobs:
  remoteJob1:
    run_on:
      type: remote
      name: remoteRunner1
      addr: 127.0.0.1 # IP address of the remote runner
    steps:
      - command: "zig build"
  remoteJob2:
    run_on: remote:remoteRunner2@127.0.0.1
    steps:
      - command: "zig build"
```

The remote runner must be connected to the manager that runs the task. If the 
desired remote runner can't be found or is not connected, the job fails.
When running the task, the manager listens on `127.0.0.1:5555` by default.

You can change the IP address and port that the remote runner connects to:

```bash
ztask runner --name runner1 --address 127.0.0.1 --port 5555
```

Add `--compress` to reduce network traffic from workspace sync, artifact
pulls, and large job log chunks.

```bash
ztask runner --name runner1 --compress
```

`--compress` and `--compress zlib` both enable zlib. Compression defaults to
off. Use `--compress none` to disable it explicitly.

### Workspace sync

Remote jobs can sync a directory between the manager and the runner over the 
same connection the jobs use. The block only affects jobs running on a remote 
runner. Add a `sync` block to a task to sync every remote job, or to a single 
job to replace it as a whole:

```yaml
name: "Sync example"
sync:
  root: .            # manager-side directory, relative to the task cwd
  mode: persistent   # ephemeral (default) | persistent | none
  direction: push    # push (default) | pull | both
  compression: true  # omit to use the runner default
  exclude:           # workspace-relative glob patterns to skip
    - .zig-cache
    - node_modules
jobs:
  build:
    run_on: remote:runner1
    steps:
      - command: "zig build"
```

Modes:
- `ephemeral` (default): the whole workspace is transferred before every
  run into a fresh directory on the runner and deleted after the run.
- `persistent`: the runner keeps the workspace between runs under its data 
  directory. After the first full transfer, only files whose size, mtime or 
  permissions changed are sent.
- `none`: disable workspace transfers. Usable as a job-level opt-out of a 
  task-level sync.

Directions:
- `push` (default): sync the manager directory to the runner before the
  job runs.
- `pull`: after a successful job, collect the runner workspace back into the 
  `root` directory. A failed run is never pulled. Collection never deletes: 
  unrelated files already in `root` survive.
- `both`: push before the run, pull after it.

Set `compression: true` (or `zlib`) to compress workspace file data on push
and pull. Set `compression: false` (or `none`) to disable it for that
workspace. Omit the field to use the runner's default.

Glob rules: patterns are `/`-separated and relative to `root`. `*`
matches within a single path segment, `**` crosses segments
(`src/**`, `**/*.zig`), `?` matches a single character, and a pattern
without `/` matches that segment at any depth.

### Job artifacts

Declare named files or directories under a job's `artifacts` block:

```yaml
artifacts:
  - name: reports
    path: "build/reports"
    when: always
```

Paths are relative to the job workspace and support the glob syntax above. A 
matching directory includes its files recursively. Use `when: success` (the 
default), `failure`, or `always` to choose when to collect. Local and remote 
jobs publish artifacts in the job's run history.

### Data directory

The data directory is where the metadata and logs for tasks and task runs is 
stored, and where new tasks are created by default. You can use `ztask env` to 
print the active path and other information.

Data directory selection:
- Project-local `.ztask/`
  - Auto-detected by walking up from the current directory. Create with `ztask 
init`
- `ZTASK_DATA_DIR` environment variable
- Default OS app data directory

### Editing tasks

Tasks can be modified using the `ztask edit` command, or manually with your 
preferred text editor. If you make manual changes, you may need to run the 
`ztask sync` command to ensure any critical updates, such as changes to the ID 
or name, are properly synchronized.

The `ztask sync` command includes a `--dry` option that allows you to preview 
the changes it would make before actually executing them.

#### Editor selection

The `edit` command determines the default editor by first checking the `EDITOR` 
and `VISUAL` environment variables. If neither is set, it attempts to select an 
appropriate editor automatically. Alternatively, you can specify an editor 
directly using the `--editor` option.

## Development

### Requirements

- Zig (see version from `build.zig.zon`)

### Build

The compiled binary can be found in `./zig-out/bin/ztask`.

```bash
zig build -Doptimize=ReleaseFast
```
> Omit the `-Doptimize=ReleaseFast` flag for a debug build.

### Compile and run
```bash
zig build run
```

### Run tests
```bash
zig build test
```
