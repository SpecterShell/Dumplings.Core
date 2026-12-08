# Dumplings.Core

Dumplings.Core is the PowerShell 7.4+ task runner for [Dumplings](https://github.com/SpecterShell/Dumplings). It loads preset-selected plugins, schedules tasks and their dependencies, and manages workers and lifecycle hooks.

Tasks contain package-specific behavior. [Dumplings.Plugins](https://github.com/SpecterShell/Dumplings.Plugins) supplies the standard task providers and WinGet services. A preset can register other plugin stores.

## Repository position

Run `Host.ps1` (or the `Index.ps1` task-runner shim) with the automation workspace as the current directory. Core can be a submodule at `Core/` or a separate checkout. The workspace supplies `Preset.yaml`, the selected stores, and `Tasks/`. Core resolves its own libraries and worker script relative to its entrypoint. The working directory controls the default preset, task root, local preferences and secrets, and output location. See the [Dumplings workspace setup](https://github.com/SpecterShell/Dumplings/blob/HEAD/README.md#getting-started).

## Usage

Run from the automation workspace. The example uses a sibling Core checkout. For the Dumplings submodule layout, use `./Core/Host.ps1` or `./Core/Index.ps1`.

```powershell
& '../Dumplings.Core/Host.ps1' -Entrypoint host.entrypoint -Arguments @{ Name = 'Vendor.Package'; Dry = $true; EnableWrite = $false; EnableMessage = $false; EnableSubmit = $false } -PassThru
& '../Dumplings.Core/Index.ps1' -Name Vendor.Package -Dry -PassThru -EnableWrite $false -EnableMessage $false -EnableSubmit $false
```

`Host.ps1` boots the Cordis plugin host (`Start-DumplingsHost` in `Libraries/Host.psm1`), activates `Activation = 'Host'` plugins (`Host.Environment`, `Host.Preferences`, `Host.Secrets`, `Host.Logging`, `Host.Telemetry`, and `Runner.TaskLoop`, falling back to minimal built-in defaults only for omitted host capabilities), and invokes the `host.entrypoint` capability. `Index.ps1` is a backward-compatible shim that forwards task-runner parameters to `Start-DumplingsHost` and falls back to `TaskLoop\Invoke-DumplingsTaskLoop` when no `host.entrypoint` plugin is selected. Both entrypoints and `Utilities/Testing` scripts provide cold-safe `[ArgumentCompleter]` tab completion via `Libraries/Completion.psm1` (`Register-DumplingsArgumentCompleter`).

`-PassThru` only controls the result. `-Dry` does not disable the legacy state writer or messaging. The explicit preferences disable the standard write, message, and submission paths without sandboxing task or hook code. Core clears the workspace's `Outputs` directory at startup, including on a dry run. See [task validation](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/lifecycle.md#validate-the-task) for dry manifest generation.

| Parameter | Entrypoint | Description |
| --- | --- | --- |
| `PresetPath` | `Host.ps1`, `Index.ps1` | Base YAML preset file. Defaults to `Preset.yaml` in the working directory. |
| `PatchPath` | `Host.ps1`, `Index.ps1` | Optional YAML row-sequence overlay files layered in order after `PresetPath`. |
| `DumpConfig` | `Host.ps1`, `Index.ps1` | Print the composed, secret-redacted configuration audit and exit without importing plugins. |
| `DumpFormat` | `Host.ps1` | Audit format for `-DumpConfig`: `Yaml` (default), `Json`, or `Object`. |
| `Entrypoint` | `Host.ps1` | Host capability invoked once the Cordis runtime starts. Defaults to `host.entrypoint`. |
| `Arguments` | `Host.ps1` | Structured dictionary passed to the host entrypoint plugin. |
| `Name` | `Index.ps1` | Task directory names or patterns. Omit to select all immediate children containing `Config.yaml`. Declared dependencies are included. |
| `Path` | `Index.ps1` | Task root. Defaults to `Tasks` under the current working directory. |
| `PassThru` | `Host.ps1`, `Index.ps1` | Returns detached results for provider tasks. Only legacy custom classes return live objects that the caller must dispose. |
| `ThrottleLimit` | `Index.ps1` | Worker count. `1` runs in the coordinator runspace. Larger values use `Start-ThreadJob` (or isolated child processes with `-WorkerIsolation Process`). |
| `WorkerIsolation` | `Index.ps1`, `Host.ps1` | Worker mode for multi-worker runs: `ThreadJob` (default) or `Process` (`ProcessWorker.ps1` child processes). |
| `MeasurePerformance` | `Host.ps1`, `Index.ps1` | Write aggregate stage counts, durations and process peak memory to `Outputs/performance.json`. |
| Remaining arguments | `Host.ps1`, `Index.ps1` | Preference overrides. A bare key such as `-Force` sets true. Pass a separate value, such as `-Timeout 7200` or `-EnableWrite $false`, to override it. |

Core loads `.env`, `Preference.yaml`, `DUMPLINGS_SECRET`, and `Secret.yaml` before building the task plan. Command-line preferences override `Preference.yaml`. `Secret.yaml` overrides matching values from `DUMPLINGS_SECRET`.

Keep runner controls in `Preference.yaml` and plugin settings in the selected row's `config`. Core can install missing `powershell-yaml` or modules listed in `PowerShellModules` during startup. Dry mode does not disable this.

## Task providers

<a id="task-contract"></a>

Each task directory contains `Config.yaml` and `Script.ps1`. The configuration is either a provider map with `Type` or a sequence of [task-scoped rows](#scoped-task-presets). `Task.Simple` and `Task.Package` in Dumplings.Plugins supply the standard types. See [task authoring](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/SKILL.md) for package state and update commands.

Core opens a task provider registry in each worker before loading plugins. An owner's declared initializer calls `Register-DumplingsTaskProvider`. The factory receives a dictionary with `Name`, `Path`, and a task-local `Config` copy. It returns one dictionary or `PSCustomObject` with the same name and path, a config dictionary, an absolute path to an existing script, and Boolean invocation flags.

```powershell
Register-DumplingsTaskProvider -Name ExampleTask -Create {
  param([Collections.IDictionary]$Properties)
  [pscustomobject]@{
    Name = $Properties.Name
    Path = $Properties.Path
    Config = $Properties.Config
    ScriptPath = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false
    InvocationSkipped = $false
  }
}
```

Declare `param($Context)` in task scripts. Core runs `BeforeTask`, then calls the provider script with `-Context $task` unless `Skip` applies. `Force` and `NoSkip` override `Skip`. Once the task is constructed, `AfterTask` runs even if it skips or the before hook or script throws. It receives the invocation error for that failure. A task blocked by its dependencies never reaches invocation.

An optional `ArtifactOwner` must implement `IDisposable` and be safe to dispose without a PowerShell runspace. Core attaches it to the invocation scope. An installer cache owner tracks owned entries in the live `InstallerFiles` map and leaves borrowed files in place. `-PassThru` returns a detached snapshot after cleanup, without live callbacks, cache handles, or ownership. A flat map with an unregistered custom type can still fall back to a legacy class and return a live object. `PackageTask` and `SimpleTask` require factories.

For a standalone provider host, import [`TaskProviders.psm1`](Libraries/TaskProviders.psm1) and [`Logging.psm1`](Libraries/Logging.psm1). Call `Initialize-DumplingsTaskProviders` before registration, pass the invocation scope to `New-DumplingsProviderTask`, then use `Invoke-DumplingsProviderTask`. Dispose the scope and call `Clear-DumplingsTaskProviders` in `finally`. Use `-IfActive` on registration when an initializer should also support command-only imports.

### Scoped task presets

A scoped task selects exactly one enabled task-provider row. It cannot register new stores or assign its task-provider row to a group. In this example the root selects `Task.Package` and supplies the runtime instance named `official-publication`.

```yaml
- id: Task.Package
  config:
    WinGetIdentifier: Vendor.Package
    DependsOn: ['#Vendor']
  bind:
    publish: [official-publication]
```

The descriptor's `TaskType` identifies the factory. An optional task-provider `Runtime.ps1` may declare only `Requires`. A root task-provider row defines a template and does not start an active task instance. A flat map inherits the sole matching template for its `Type`. If several match, select one by row ID.

The factory also receives a read-only `Services` map and `TaskPreset` provenance: `Path` (task configuration file), `RootPath` (root preset file), `EntryId`, and `ConfigOrigins`. An unbound optional role is absent. An explicit `publish: []` supplies an empty list, which disables publication on the package provider without falling back to legacy submission. This service route is opt-in.

A task can also select runtime plugin rows from the root's trusted stores. Reusing a root row ID overlays its settings in the task without mutating the root. Bindings select the local ID first. Borrowing a root service requires an explicit ID and that service must be ungrouped. A borrowed service keeps its existing bindings. Overlay its row as well if this task needs different dependencies.

Core checks task-provider config during planning and validates the scoped service graph before applying any task instances. Worker imports include the selected tasks' owner closure. Task-only owners can declare `BeforeTask`, `AfterTask`, and `TaskCompleted`. Owners with other lifecycle phases must be in the root plan. Core disposes the task runtime before closing the task scope and leaves borrowed root services open. A task runtime cannot reconfigure a shared command module.

Runtime callbacks can call `$Context.GetConfigDirectory('/Path')` to resolve a path relative to the preset file that supplied it. The argument is a JSON Pointer into the effective configuration. Descriptor defaults resolve relative to the plugin directory.

## Dependency planning

`DependsOn` accepts a task name or an array of names. Core expands dependencies, rejects missing tasks and cycles, and grants ready tasks in deterministic order. A failed or skipped dependency blocks its descendants before task construction. Workers can take other ready tasks while a dependency is running.

Declare dependencies in `Config.yaml`. Neither a name beginning with `#` nor access to shared storage creates an edge. See [shared vendor data](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/author-dumplings-task/references/task/dependencies-and-providers.md#share-vendor-data-explicitly) for the scheduled provider pattern.

Running tasks can also dynamically enqueue in-memory child tasks via `Add-DumplingsTask -Name <id> -Type <provider> -Config <dict> -ScriptBlock { param($Context) ... } [-Data <obj>] [-InitialState <dict>] [-LastState <dict>] [-DependsOn <names>]`. Script text is recompiled inside the executing worker and payloads are deep-copied, so dynamically spawned tasks run safely across `ThreadJob` and `Process` workers with bounded depth and count limits (`MaxDynamicDepth`, `MaxDynamicTasks`).

## Measurements

Use `-MeasurePerformance` to collect Core's built-in `Startup`, `Planning`, `Imports`, `TaskExecution`, `QueueWait`, and `Shutdown` durations (plus any bounded stages registered by plugins via `RegisterStage(...)`) when those stages execute. Measurements contain aggregate counts and elapsed milliseconds, never task names, URLs, tokens, exception messages or request bodies. The switch does not enable submission, messaging or state writes.

When WinGet.Update actually invokes a parser, its optional `Parsers` section breaks down `Parsing` by family. Cache hits add no time or count. A generic EXE attempt without a resolved family stays in a separate bucket. Sort these rows by total `Milliseconds` to find where a run spent time. Dividing by `Count` gives the mean adapter cost, including any detection, child processes or nested analysis inside that call. These times can overlap across workers.

Stage measurements overlap. Startup includes planning, and manifest processing can include downloading, hashing, and parsing. Summed worker durations may exceed wall time. Peak working set measures the runner process only. See the [Dumplings benchmark harness](https://github.com/SpecterShell/Dumplings/blob/HEAD/Utilities/Testing/README.md#benchmarking) for synthetic runner and static parser workloads.

## Runner state

Core initializes these globals for modules and tasks.

| Variable | Purpose |
| --- | --- |
| `$Global:DumplingsRoot` | Project root, taken from the current working directory. |
| `$Global:DumplingsPreference` | Ordered preferences after file and command-line merging. |
| `$Global:DumplingsSecret` | Ordered secret values after environment and file merging. |
| `$Global:DumplingsStorage` | Process-wide synchronized storage shared by worker runspaces. |
| `$Global:DumplingsSessionStorage` | Runspace-local storage, including the worker's root `PluginRegistry` and `PluginRuntime`. |
| `$Global:DumplingsCache` | Temporary directory removed at runner shutdown. |
| `$Global:DumplingsOutput` | Clean `Outputs` directory for artifacts from the current run. |

The synchronized storage table does not protect mutations to stored objects. Share immutable values or thread-safe objects, and use `DependsOn` to order tasks.

## Module loading

Core resolves the selected plugins and their dependency closure before starting workers. Registering a trusted store makes its descriptors available without importing its plugins. Store paths are relative to the preset. Checkout and exported stores use the same [owner descriptors](https://github.com/SpecterShell/Dumplings.Plugins/blob/HEAD/docs/plugin-layout.md#descriptor). `Read-DumplingsPluginDescriptor` in [`PluginLayout.psm1`](Libraries/PluginLayout.psm1) validates descriptors without importing code. See [compose the root preset](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/plugin-loading.md#compose-the-root-preset) for row syntax and examples.

The format draws on the Cordis loader's [entry format](https://github.com/deepseek-ai/deepseek-harness/blob/master/vendor/loader/src/config/entry.ts) and the include plugin's [field replacement rules](https://github.com/deepseek-ai/deepseek-harness/blob/master/vendor/include/src/patch.ts) from the MIT-licensed 1.1.0 releases of `@deepseek-ai/cordis-plugin-loader` and `@deepseek-ai/cordis-plugin-include`. Core does not depend on those packages or implement JavaScript expressions or hot reload. `PluginPreset.psm1` and `PluginStore.psm1` share one YAML row-sequence format (`id`, `name`, `config`, `bind`, `disabled`, `group`, `isolate`, `insert`, `core:group`, and `core:include` bundle files such as `Presets/{core,parsers,gpl-parsers}.yaml`) with `-PatchPath` overlay support and `Format-DumplingsPresetAudit` for secret-redacted composition output.

An enabled runtime row starts one instance identified by the row ID. The owner's `Runtime.ps1` returns one dictionary with `Apply` and optional `Provides` and `Requires`. Core merges descriptor defaults with the effective row configuration and validates it against the descriptor schema when present. An overlay of the same row ID merges nested configuration maps, replaces arrays and scalars, and replaces bindings per role. A command dependency loads its commands and hooks without starting an instance or binding a service. Descriptors can set `Activation` to `Eager` (default), `Lazy` (defers `Modules` import until `$Context.LoadModules()` or `$Runtime.LoadPlugin($Id)`), or `Host` (for host entrypoints such as `Runner.TaskLoop`).

```powershell
@{
  Requires = @{
    sources = @{ Capability = 'winget.repository.read'; Multiple = $true }
    publish = @{ Capability = 'winget.manifest.publication'; Multiple = $true; Optional = $true }
  }
}
```

This excerpt declares two service roles in a runtime definition. `Multiple` and `Optional` default to false. Bind an array role to an ordered list of distinct row IDs, and a singleton role to one ID. Unbound required singletons can select a unique local provider. Required arrays need an explicit nonempty list. An omitted or null optional binding leaves the role absent. An empty optional array is an explicit selection. Existing capability-keyed requirements such as `Requires = @{ 'fixture.read' = $null }` still work.

`New-DumplingsModuleConfigurationDefinition -ModulePath $ModulePath` builds a definition for an already imported command module at an absolute path. It sets that module's `$Script:DumplingsPluginConfiguration` for the instance lifetime and restores the previous value on cleanup. Only one configuration instance per module can run in a runspace, and task scopes cannot change it. See [configure a runtime owner](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/plugin-loading.md#configure-a-runtime-owner) for an example.

For tools outside the runner, see [load a checkout preset](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/plugin-loading.md#load-a-checkout-preset). `Get-DumplingsPluginLoadPlan` plans without importing (accepting `-PatchPath`). Dot-source `Import-DumplingsPluginLoadPlan` to load and initialize in the calling runspace, then dispose the returned non-null `Runtime` in its creating runspace. The caller owns the imported modules.

### Export a store

Use `Export-DumplingsPluginStore -StorePath $Store -Plugin $Ids -DestinationPath $Destination` from [`Libraries/PluginStore.psm1`](Libraries/PluginStore.psm1). It copies the selected dependency closure to `<destination>/Plugins/<id>/` without changing owner paths. The destination must be new and outside the source stores. Runtime exports retain source and license files. Use `-IncludeDevelopment` to add owner tests and tools or `-IncludeCore` to bundle the host.

The generated `Import-Plugins.ps1` loads commands and initializers without activating instances or running lifecycle hooks. See [load standalone owner commands](https://github.com/SpecterShell/Dumplings/blob/HEAD/.agents/skills/use-dumplings-functions/references/plugin-loading.md#load-standalone-owner-commands) for import examples and the bundled Core option.

### Lifecycle hooks

Core runs only the `Hooks/<phase>.ps1` scripts declared by selected plugin owners. Coordinator hooks cannot depend on initialization that runs only in workers.

| Hook | Scope | Typical use |
| --- | --- | --- |
| `RunnerStarting` | Coordinator, once | Initialize process-wide brokers or shared resources. |
| `WorkerStarting` | Every worker | Initialize runspace-local state. |
| `BeforeTask` | Worker, before invoking a constructed task | Assign task ownership or acquisition context. |
| `AfterTask` | Worker, before disposing task resources | Release runspace-bound resources after a task succeeds, skips, or fails. |
| `TaskCompleted` | Worker, after task runtime and scope disposal | Observe `Outcome` and `InvocationError`. Observer failures warn without changing the outcome. |
| `WorkerStopping` | Every worker | Dispose runspace-local resources. |
| `BeforeForcedWorkerStop` | Coordinator, when jobs remain active at shutdown | Capture diagnostics and stop resources before terminating jobs. |
| `RunnerStopping` | Coordinator, once | Drain queues and dispose process-wide resources. |

Startup and `BeforeTask` hooks run in dependency order and stop on the first failure. Cleanup dispatch runs in reverse order, attempts every hook, and aggregates failures. Scripts receive one mutable `-Context` dictionary. Keep plugin-specific state under `Context.Items`. Coordinator hooks expose `StopReason`, `RunningJobs`, and `TaskStates`. Task states are `Pending`, `Running`, `Succeeded`, `Failed`, `Skipped`, and `Blocked`. In worker hooks, `PluginRegistry` and `PluginRuntime` expose the worker's root Cordis registry and runtime (attached to `$WorkerHookContext.Scope`). `Registry` is the separate coordinator registry for [source providers](#providers-and-resource-ownership).

## Providers and resource ownership

A plugin or module can register shared services in its `providers:register` hook (which runs once for the coordinator and once per `ProcessWorker` child process before `$Registry.Seal()`), or in `runner:starting` / `RunnerStarting` for coordinator-only `ThreadJob` providers. Once startup hooks return, Core seals the `ProviderRegistry` and invokes `task-loop:planned` so plugins (such as `Source.Core` for package source providers) can validate and bind task-level configuration before any worker starts.

For example, a plugin can register a shared HTTP client owned by the registry's resource scope:

```powershell
# Plugins/Example/Runtime.ps1
$Context.On('providers:register', {
  param($EventContext)
  $client = [Net.Http.HttpClient]::new()
  $EventContext.Scope.Own($client)
  $EventContext.Registry.Register('http', 'managed', $client)
})
```

Capability names and provider IDs are case-sensitive. An empty service ID resolves the sole registered implementation of that capability. Services shared across workers must support concurrent use.

Run hooks own run-wide services, worker hooks own worker-local resources, and task hooks own resources for one invocation. Register managed resources with `$Scope.Own()` or `$Scope.OwnAsync()`. Publishing a service does not transfer ownership. Scopes dispose resources in reverse acquisition order and attempt every disposal even if one fails. On forced shutdown the coordinator disposes surviving worker scopes after stopping the jobs and before `RunnerStopping`. Give scopes only resources whose disposal is safe on that thread. Keep PowerShell cleanup that requires the worker runspace in stopping or after-task hooks.

## Plugin instance runtime

Use `PluginRuntime.psm1` to compose trusted plugin instances in a single PowerShell runspace. The caller supplies the instance definitions and configuration. This API does not discover stores or start workers. Run this example from the Core repository root:

```powershell
Import-Module .\Libraries\PluginRuntime.psm1
$Runtime = Start-DumplingsPluginRuntime -Plugin @(
  @{
    Id = 'Parser.Example'
    Provides = @('installer.family')
    Config = @{ Family = 'example' }
    Apply = {
      param($Context, $Config)
      $Context.Provide('installer.family', @{ Family = $Config.Family })
    }
  }
)
try {
  $Family = $Runtime.Registry.Resolve('installer.family', 'Parser.Example')
  # Use $Family while the runtime is open.
} finally { $Runtime.Dispose() }
```

`Apply` receives `$Context` and an instance-owned copy of its YAML-shaped `Config` dictionary. Use `Requires = @{ 'installer.family' = 'Parser.Example' }` to inject a specific provider, or use `$null` to require the only provider of that capability. `Context.Services` contains only declared requirements. Required capabilities must resolve before any `Apply` runs, and every declared `Provides` must be published during `Apply`. Capability names and instance IDs are case-sensitive. To supply a host service, include a provider instance that publishes the borrowed object without owning it.

Call `$Context.On($Name, $Handler)` during `Apply` to register a named hook. `Invoke-DumplingsPluginHook -Runtime $Runtime -Name $Name -Context $Payload` calls handlers in dependency and registration order. A handler receives the payload and its own plugin context as positional arguments. The default `Notify` mode discards output and stops on failure. With `-Reverse`, it calls every handler in reverse order and reports failures together.

`-Mode Bail` stops at the first result other than no output, `$null`, or Boolean `$false`. Zero and empty strings still stop dispatch. `-Mode Waterfall -Terminal { param($Payload) ... }` wraps the terminal callback in the registered handlers. A handler can call its third argument, `$Next`, via `$Next.Invoke()` once before returning. Returning without calling it ends the chain. If no handler is registered, the terminal runs directly. Bail and Waterfall callbacks can emit at most one result. Use `return ,$Array` to return an array as one result. Neither mode accepts `-Reverse`.

`$Context.Effect($Setup)` runs setup immediately. Setup receives its plugin context and must return exactly one undo scriptblock, which also receives that context. Keep state shared by callbacks in `Context.Items`. If setup can fail before returning its undo, it must clean up its own partial work. Use `Context.Scope.Own()` for managed disposables. Publishing a service does not transfer ownership.

Disposal and failed activation unwind instances in reverse dependency order, including a partially applied instance. Core removes its hooks, undoes its effects in reverse order, then closes its managed scope. Cleanup attempts continue after failures.

The runspace that creates a runtime owns its dispatch, continuations, and disposal. For workers, pass plain configuration and the module or plugin path, import it in each worker, build its instance definitions there, and dispose its runtime in that worker's `finally`. Do not pass a live runtime, context, continuation, or scriptblock (including a service that holds one) to a worker through shared storage or `$using:`.

### Service groups and realms

Set `group` on a preset runtime row (or use `core:group` with `insert` and optional `isolate` capability lists) to start instances in a named child `PluginRealm`. Use `Group` in direct runtime definitions and instance documents. Group names and instance IDs are case-sensitive. Instance IDs remain unique across the whole preset, so use different row IDs when selecting the same owner more than once. Omit `group` for the root or set it to `null` in a later row to return an instance to the root.

```yaml
- id: west
  name: core:group
  isolate: [example.read]
  insert:
    - { id: west-reader, name: Example.Reader }
    - { id: west-consumer, name: Example.Consumer, bind: { example.read: west-reader } }
```

Each `PluginRealm` owns a dedicated child `ResourceScope` and its own `PluginFiber` tree. Without `isolate`, a child realm inherits non-isolated parent services via `ResolveHierarchical`; isolated capabilities resolve only within the realm. Core checks all groups' service graphs before any `Apply` callbacks run.

Call `$Runtime.GetGroup('west')` to get that group's registry or dispatch its runtime hooks. Disposing the child drains its managed async hooks and closes its instances and child `ResourceScope` without stopping siblings. Disposing the root closes remaining children in reverse activation order, then closes the ungrouped instances. Start a new runtime to change the composition.

Groups isolate runtime services, instance resources, and hooks registered through `On` or `OnAsync`. Modules, owner lifecycle scripts, and globals still share one runspace. A command module still allows only one active configuration instance per runspace.

### Managed async hooks

During `Apply`, call `$Context.OnAsync($Name, $Handler)` with a managed implementation of `Dumplings.Core.IAsyncPluginHookHandler`. Its `InvokeAsync(object payload, CancellationToken cancellationToken)` method returns `ValueTask<object>`. The handler receives only the payload and token. Give it any required managed services at construction. Registration rejects scriptblocks, delegates, and classes defined in PowerShell. Neither the handler nor its cancellation callbacks may depend on a PowerShell runspace. Do not pass PowerShell callbacks or the plugin context through the payload or services.

Call `Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name $Name -Context $Payload` from the creating runspace. It returns the original `Task<object>` without waiting. `Notify` runs in dependency and registration order, discards results, and stops on the first failure. `ParallelNotify` runs handlers concurrently and waits for all of them, then reports any failures together. `Bail` runs in order and returns the first result other than null or Boolean false. Both notification modes and a Bail with no result complete with null. Async dispatch calls only `OnAsync` handlers and has no `-Reverse` or `-Terminal` parameters.

Dispatches can overlap. Make handlers, shared services, and payloads safe for that use. Callers observe results and failures on the returned task and can pass `-CancellationToken` to cancel one dispatch. Runtime disposal requests cancellation of all active dispatches and waits for them before undoing effects or closing instance scopes. Cancellation is cooperative: a handler that ignores it can delay disposal. Use `Context.Scope.OwnAsync()` for managed async resources the plugin owns. Dispose the runtime from its creating runspace.

### Compile instance data

`Read-DumplingsPluginPreset -Document $Document -Catalog $Catalog` (or `-Path`/`-PatchPath`) takes a row-sequence preset and a trusted catalog from the current runspace. It returns enabled instance definitions without activating them. Pass those definitions to `Start-DumplingsPluginRuntime`, which checks for missing or ambiguous providers before activation using `PluginGraphPlanner`.

## Concurrency and timeouts

With `ThrottleLimit` greater than one, Core starts named thread jobs when `-WorkerIsolation` is `ThreadJob` (the default), sharing the ready-task scheduler, run context, `$Global:DumplingsStorage`, and worker diagnostics; `Timeout` limits how long the coordinator waits for these jobs in seconds (default `3000`, whole-run, not per-task, and does not apply to the inline worker at `ThrottleLimit 1`). With `-WorkerIsolation Process` (`ProcessWorker.ps1`), each task runs in a supervised child `pwsh` process with a per-task `Timeout` deadline (killing the process tree on timeout), its own worker-local `ProviderRegistry` populated via the `providers:register` hook, bounded per-producer data handoff via `Publish-DumplingsTaskExport` / `Get-DumplingsTaskExport`, and an authenticated local IPC broker (`Libraries/CoordinatorRpc.psm1`) for coordinator-owned operations such as exclusive claims, queued messaging, and completion status records. At forced shutdown, Core reports worker task diagnostics, cancels scheduling, runs forced-stop hooks if workers remain active, then stops and removes the workers.

Compiled C# sources and pinned NuGet assemblies use content-hash disk caches outside Git (`$env:DUMPLINGS_ASSEMBLY_CACHE`, defaulting to `$env:LOCALAPPDATA/Dumplings/AssemblyCache` on Windows or `~/.cache/dumplings/assemblies` on Linux/macOS; `$env:DUMPLINGS_NUGET_CACHE` for `NuGetPackages.psd1` downloads with offline local fallbacks).

[`Libraries/Synchronization.psm1`](Libraries/Synchronization.psm1) provides POSIX-safe `Use-Mutex`, `Use-Semaphore`, and `Use-Monitor` helpers. These helpers release ownership in `finally`.

## Libraries

| Library | Responsibility |
| --- | --- |
| `AssemblyCache.psm1` | Content-hash C# assembly disk cache (`DUMPLINGS_ASSEMBLY_CACHE`) shared by Core and plugins. |
| `Completion.psm1` | Cold-safe `[ArgumentCompleter]` helpers and `Register-DumplingsArgumentCompleter` for Core, `Utilities/Testing`, and plugins. |
| `CoordinatorRpc.psm1` | Authenticated cross-platform local IPC broker (`Assets/IpcBroker.cs`) bridging child `ProcessWorker` requests to coordinator-registered plugin handlers. |
| `Execution.psm1` | Ready-task scheduling, detached configuration/payload copies (`Assets/Execution.cs` `CoreDataHelper`), dynamic task spawning (`Add-DumplingsTask`), per-producer task exports (`Publish-DumplingsTaskExport` / `Get-DumplingsTaskExport`), and sanitized performance measurements. |
| `Framework.psm1` | Source provider registration, task binding and invocation over the managed provider registry and resource scopes. |
| `Host.psm1` | Primary Cordis host entrypoint (`Start-DumplingsHost`), `host:bootstrap`/`host:starting`/`host:stopping` lifecycle, preset audit (`Format-DumplingsPresetAudit`), and `core.host` service. |
| `Logging.psm1` | Shared runner and task log rendering (`Set-DumplingsLogSink` / `Get-DumplingsLogSink`). |
| `ModuleHooks.psm1` | Hook discovery and ordered invocation. |
| `PluginLayout.psm1` | Descriptor validation (`Activation`, `Runtime`, `Defaults`, `ConfigSchema`) and dependency ordering. |
| `PluginStore.psm1` | Preset load planning (`-PatchPath`), cached `DefaultsData`, and plugin store export. |
| `PluginRuntime.psm1` | Standalone activation, `PluginRealm`/`PluginFiber` hierarchy, zero-cost `Lazy` loading, hooks, and effects over `Assets/Framework.cs`. |
| `PluginPreset.psm1` | Unified row-sequence preset loader (`-PatchPath`, `insert`, `core:group`, `isolate`, deep-merge `config` via `CoreDataHelper`). |
| `Synchronization.psm1` | Exception-safe mutex, semaphore, and monitor scopes. |
| `TaskDependency.psm1` | Task ordering from explicit `DependsOn` declarations (`Assets/Execution.cs` `TaskDependencyPlanner`). |
| `TaskLoop.psm1` | Decoupled task loop (`Invoke-DumplingsTaskLoop`) invoked by `Runner.TaskLoop` or the `Index.ps1` fallback. |
| `TaskProviders.psm1` | Task factory registration, context validation, invocation, and detached results. |
| `WorkerState.psm1` | Cross-runspace tracking of the task most recently dequeued by each worker. |

## Testing

From the Core repository root:

```powershell
Invoke-Pester .\Tests
Invoke-ScriptAnalyzer .\Host.ps1, .\Index.ps1, .\Worker.ps1, .\Libraries\*.psm1
```

Runner tests build isolated workspaces in Pester's `$TestDrive`. Keep external services mocked and do not execute installers. Installer fixtures and end-to-end package validation belong to [Dumplings development](https://github.com/SpecterShell/Dumplings/blob/HEAD/README.md#development).

## License

Dumplings.Core is licensed under the [Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for attribution.
