// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.IO;
using System.Threading;
using System.Threading.Tasks;

namespace Dumplings.Core
{
    /// <summary>A managed hook that does not require a PowerShell runspace.</summary>
    public interface IAsyncPluginHookHandler
    {
        /// <summary>Handles a payload and optionally returns a Bail result.</summary>
        ValueTask<object> InvokeAsync(object payload, CancellationToken cancellationToken);
    }

    public enum AsyncPluginHookMode { Notify, ParallelNotify, Bail }

    /// <summary>A snapshot of the handler reference and its diagnostic identity.</summary>
    public readonly struct AsyncPluginHookSubscription
    {
        internal readonly string PluginId;
        internal readonly IAsyncPluginHookHandler Handler;

        public AsyncPluginHookSubscription(string pluginId, IAsyncPluginHookHandler handler)
        {
            PluginId = pluginId;
            Handler = handler ?? throw new ArgumentNullException(nameof(handler));
        }
    }

    /// <summary>Runs managed plugin hooks and drains active dispatches before instance cleanup.</summary>
    public sealed class AsyncPluginHookDispatcher : IDisposable
    {
        private readonly object gate = new object();
        private readonly CancellationTokenSource shutdown = new CancellationTokenSource();
        private readonly HashSet<Task<object>> active = new HashSet<Task<object>>();
        private bool closed;

        /// <summary>
        /// Queues a dispatch. The caller supplies a private snapshot in dependency and registration
        /// order and transfers the array to the dispatcher. The payload must be safe for managed use.
        /// </summary>
        public Task<object> Dispatch(string name, object payload, AsyncPluginHookMode mode,
            AsyncPluginHookSubscription[] steps, CancellationToken cancellationToken)
        {
            lock (gate)
            {
                if (closed)
                    throw new ObjectDisposedException(nameof(AsyncPluginHookDispatcher));
                if (cancellationToken.IsCancellationRequested)
                    return Task.FromCanceled<object>(cancellationToken);
                if (steps.Length == 0)
                    return Task.FromResult<object>(null);

                // Expose only the completion, not a worker task whose state can capture the snapshot.
                var completion = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);
                active.Add(completion.Task);
                _ = Task.Run(() => RunAsync(name, payload, mode, steps, cancellationToken, completion));
                return completion.Task;
            }
        }

        private async Task RunAsync(string name, object payload, AsyncPluginHookMode mode,
            AsyncPluginHookSubscription[] steps, CancellationToken cancellationToken,
            TaskCompletionSource<object> completion)
        {
            object result = null;
            Exception error = null;
            CancellationToken canceled = default;
            using (var linked = CancellationTokenSource.CreateLinkedTokenSource(shutdown.Token, cancellationToken))
            {
                var token = linked.Token;
                try { result = await DispatchAsync(name, payload, mode, steps, token).ConfigureAwait(false); }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { canceled = token; }
                catch (Exception failure) { error = failure; }
            }

            Array.Clear(steps);
            lock (gate)
            {
                active.Remove(completion.Task);
                if (error != null)
                    completion.SetException(error);
                else if (canceled.IsCancellationRequested)
                    completion.SetCanceled(canceled);
                else
                    completion.SetResult(result);
            }
        }

        private static async Task<object> DispatchAsync(string name, object payload, AsyncPluginHookMode mode,
            AsyncPluginHookSubscription[] steps, CancellationToken token)
        {
            if (mode == AsyncPluginHookMode.ParallelNotify)
            {
                var tasks = new Task[steps.Length];
                for (int i = 0; i < steps.Length; i++)
                {
                    var step = steps[i];
                    tasks[i] = Task.Run(async () => { await InvokeAsync(name, payload, step, token).ConfigureAwait(false); });
                }
                var all = Task.WhenAll(tasks);
                try { await all.ConfigureAwait(false); }
                catch when (all.IsFaulted)
                {
                    throw new AggregateException($"Plugin hook '{name}' failed.", all.Exception.InnerExceptions);
                }
                return null;
            }

            foreach (var step in steps)
            {
                var result = await InvokeAsync(name, payload, step, token).ConfigureAwait(false);
                if (mode == AsyncPluginHookMode.Bail && result != null && !(result is bool value && !value))
                    return result;
            }
            return null;
        }

        private static async Task<object> InvokeAsync(string name, object payload,
            AsyncPluginHookSubscription step, CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            try { return await step.Handler.InvokeAsync(payload, token).ConfigureAwait(false); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { throw; }
            catch (Exception error)
            {
                throw new InvalidOperationException($"Plugin '{step.PluginId}' hook '{name}' failed: {error.Message}", error);
            }
        }

        /// <summary>Stops dispatch, requests cooperative cancellation and waits for active handlers.</summary>
        public void Dispose()
        {
            Task<object>[] pending;
            lock (gate)
            {
                if (closed)
                    return;
                closed = true;
                pending = new Task<object>[active.Count];
                active.CopyTo(pending);
            }

            try { shutdown.Cancel(); }
            finally
            {
                // The dispatch caller owns its result, fault or cancellation, even during shutdown.
                try { Task.WhenAll(pending).GetAwaiter().GetResult(); }
                catch (Exception) { }
                finally { shutdown.Dispose(); }
            }
        }
    }

    /// <summary>
    /// Registers providers by ordinal capability and ID. Sealing permits concurrent
    /// resolution but does not make the provider instances themselves thread-safe.
    /// </summary>
    public sealed class ProviderRegistry : IDisposable
    {
        private readonly object gate = new object();
        private Dictionary<string, SortedDictionary<string, object>> providers =
            new Dictionary<string, SortedDictionary<string, object>>(StringComparer.Ordinal);
        private bool sealedRegistry;

        /// <summary>Registers an implementation for a unique capability and ID before sealing.</summary>
        public void Register(string capability, string id, object implementation)
        {
            lock (gate)
            {
                EnsureNotDisposed();
                if (string.IsNullOrWhiteSpace(capability))
                    throw new ArgumentException("A capability is required.", nameof(capability));
                if (string.IsNullOrWhiteSpace(id))
                    throw new ArgumentException("A provider ID is required.", nameof(id));
                if (implementation == null)
                    throw new ArgumentNullException(nameof(implementation));
                if (sealedRegistry)
                    throw new InvalidOperationException("The provider registry is sealed.");

                if (!providers.TryGetValue(capability, out var entries))
                {
                    entries = new SortedDictionary<string, object>(StringComparer.Ordinal);
                    providers.Add(capability, entries);
                }
                if (entries.ContainsKey(id))
                    throw new InvalidOperationException($"Provider '{id}' is already registered for capability '{capability}'.");

                entries.Add(id, implementation);
            }
        }

        /// <summary>Closes registration and enables resolution.</summary>
        public void Seal()
        {
            lock (gate)
            {
                EnsureNotDisposed();
                sealedRegistry = true;
            }
        }

        /// <summary>Resolves a provider by ID, or selects the only provider when ID is null or empty.</summary>
        public object Resolve(string capability, string id)
        {
            lock (gate)
            {
                EnsureNotDisposed();
                if (string.IsNullOrWhiteSpace(capability))
                    throw new ArgumentException("A capability is required.", nameof(capability));
                if (!sealedRegistry)
                    throw new InvalidOperationException("The provider registry must be sealed before resolving providers.");

                if (providers.TryGetValue(capability, out var entries))
                {
                    if (!string.IsNullOrEmpty(id))
                    {
                        if (entries.TryGetValue(id, out var implementation))
                            return implementation;
                    }
                    else if (entries.Count > 1)
                    {
                        throw new InvalidOperationException(
                            $"Capability '{capability}' is ambiguous. Registered provider IDs: {string.Join(", ", entries.Keys)}.");
                    }
                    else
                    {
                        foreach (var implementation in entries.Values)
                            return implementation;
                    }
                }

                if (string.IsNullOrEmpty(id))
                    throw new KeyNotFoundException($"No providers are registered for capability '{capability}'.");
                throw new KeyNotFoundException($"Provider '{id}' is not registered for capability '{capability}'.");
            }
        }

        /// <summary>Attempts to resolve a provider without throwing on missing entries.</summary>
        public bool TryResolve(string capability, string id, out object implementation)
        {
            lock (gate)
            {
                EnsureNotDisposed();
                if (string.IsNullOrWhiteSpace(capability))
                    throw new ArgumentException("A capability is required.", nameof(capability));
                if (!sealedRegistry)
                    throw new InvalidOperationException("The provider registry must be sealed before resolving providers.");

                if (providers.TryGetValue(capability, out var entries))
                {
                    if (!string.IsNullOrEmpty(id))
                    {
                        if (entries.TryGetValue(id, out implementation))
                            return true;
                    }
                    else if (entries.Count > 1)
                    {
                        throw new InvalidOperationException(
                            $"Capability '{capability}' is ambiguous. Registered provider IDs: {string.Join(", ", entries.Keys)}.");
                    }
                    else
                    {
                        foreach (var value in entries.Values)
                        {
                            implementation = value;
                            return true;
                        }
                    }
                }

                implementation = null;
                return false;
            }
        }

        /// <summary>Returns the registered provider IDs for a capability in ordinal order.</summary>
        public string[] GetProviderIds(string capability)
        {
            lock (gate)
            {
                EnsureNotDisposed();
                if (string.IsNullOrWhiteSpace(capability) || !providers.TryGetValue(capability, out var entries))
                    return Array.Empty<string>();
                var ids = new string[entries.Count];
                entries.Keys.CopyTo(ids, 0);
                return ids;
            }
        }

        /// <summary>Releases all registrations without disposing the borrowed implementations.</summary>
        public void Dispose()
        {
            lock (gate)
                providers = null;
        }

        private void EnsureNotDisposed()
        {
            if (providers == null)
                throw new ObjectDisposedException(nameof(ProviderRegistry));
        }
    }

    /// <summary>Owns managed resources and child scopes in reverse registration order.</summary>
    public sealed class ResourceScope : IDisposable, IAsyncDisposable
    {
        private readonly string name;
        private readonly object gate;
        private LinkedList<(IDisposable Sync, IAsyncDisposable Async)> resources =
            new LinkedList<(IDisposable Sync, IAsyncDisposable Async)>();
        private LinkedListNode<(IDisposable Sync, IAsyncDisposable Async)> parentEntry;
        private Task disposal;

        /// <summary>Creates a root scope with a name for cleanup diagnostics.</summary>
        public ResourceScope(string name) : this(name, new object())
        {
        }

        /// <summary>Diagnostic name assigned to this scope.</summary>
        public string Name => name;

        /// <summary>Indicates whether disposal has started or completed.</summary>
        public bool IsDisposed
        {
            get
            {
                lock (gate)
                    return resources == null;
            }
        }

        private ResourceScope(string name, object gate)
        {
            if (string.IsNullOrWhiteSpace(name))
                throw new ArgumentException("A scope name is required.", nameof(name));
            this.name = name;
            this.gate = gate;
        }

        /// <summary>Creates an owned child that detaches when closed independently.</summary>
        public ResourceScope CreateChild(string name)
        {
            lock (gate)
            {
                EnsureOpen();
                var child = new ResourceScope(name, gate);
                child.parentEntry = resources.AddLast((null, child));
                return child;
            }
        }

        /// <summary>
        /// Takes ownership via IDisposable, even if the resource also supports async disposal.
        /// Cleanup must not depend on a PowerShell runspace or a particular thread.
        /// </summary>
        public void Own(IDisposable resource)
        {
            if (resource == null)
                throw new ArgumentNullException(nameof(resource));

            lock (gate)
            {
                EnsureOpen();
                resources.AddLast((resource, null));
            }
        }

        /// <summary>
        /// Takes ownership via IAsyncDisposable. Cleanup must not depend on a PowerShell runspace
        /// or require a continuation on the caller's synchronization context or scheduler.
        /// </summary>
        public void OwnAsync(IAsyncDisposable resource)
        {
            if (resource == null)
                throw new ArgumentNullException(nameof(resource));

            lock (gate)
            {
                EnsureOpen();
                resources.AddLast((null, resource));
            }
        }

        private void EnsureOpen()
        {
            if (resources == null)
                throw new ObjectDisposedException(name);
        }

        /// <summary>Closes the scope and waits synchronously for managed cleanup.</summary>
        public void Dispose() => DisposeAsync().AsTask().GetAwaiter().GetResult();

        /// <summary>
        /// Closes the scope, awaits each managed resource in reverse order, and aggregates failures.
        /// Concurrent callers share pending cleanup. Calls after completion are no-ops.
        /// Owned resources must not call back into disposal of this scope.
        /// </summary>
        public ValueTask DisposeAsync()
        {
            LinkedList<(IDisposable Sync, IAsyncDisposable Async)> pending;
            TaskCompletionSource completion;
            lock (gate)
            {
                if (resources == null)
                    return disposal == null ? default : new ValueTask(disposal);

                // Detach at closure, even if cleanup later fails.
                if (parentEntry != null)
                {
                    parentEntry.List.Remove(parentEntry);
                    parentEntry = null;
                }

                pending = resources;
                resources = null;
                // Clear child links before draining the private list outside the lock.
                foreach (var resource in pending)
                {
                    if (resource.Async is ResourceScope child && child.gate == gate && child.parentEntry?.List == pending)
                        child.parentEntry = null;
                }

                completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                disposal = completion.Task;
            }

            _ = DrainAsync(pending, completion);
            return new ValueTask(completion.Task);
        }

        private async Task DrainAsync(LinkedList<(IDisposable Sync, IAsyncDisposable Async)> pending,
            TaskCompletionSource completion)
        {
            List<Exception> failures = null;
            while (pending.Last != null)
            {
                var resource = pending.Last.Value;
                pending.RemoveLast();
                try
                {
                    if (resource.Async != null)
                        await resource.Async.DisposeAsync().ConfigureAwait(false);
                    else
                        resource.Sync.Dispose();
                }
                catch (Exception failure)
                {
                    if (failures == null)
                        failures = new List<Exception>();
                    failures.Add(failure);
                }
            }

            lock (gate)
            {
                if (failures == null)
                    completion.SetResult();
                else
                    completion.SetException(new AggregateException($"Resource scope '{name}' failed to dispose all resources.", failures));
                disposal = null;
            }
        }
    }

    /// <summary>
    /// O(V + E) deterministic topological planner for plugin and instance dependency graphs.
    /// Uses ordinal identifier comparison and rejects missing nodes, cycles, and module basename collisions.
    /// </summary>
    public static class PluginGraphPlanner
    {
        /// <summary>Checks whether a string matches [A-Za-z][A-Za-z0-9.-]* without regex overhead.</summary>
        public static bool IsValidIdentifier(string value)
        {
            if (string.IsNullOrEmpty(value))
                return false;
            char first = value[0];
            if (!((first >= 'A' && first <= 'Z') || (first >= 'a' && first <= 'z')))
                return false;
            for (int i = 1; i < value.Length; i++)
            {
                char c = value[i];
                if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-'))
                    return false;
            }
            return true;
        }

        /// <summary>
        /// Computes the dependency closure and deterministic ordinal topological startup order
        /// for selected plugins or runtime instances.
        /// </summary>
        public static string[] ResolveOrder(IDictionary definitions, string[] selectedPlugins)
        {
            if (definitions == null)
                throw new ArgumentNullException(nameof(definitions));
            if (selectedPlugins == null || selectedPlugins.Length == 0)
                return Array.Empty<string>();

            var lookup = new Dictionary<string, IDictionary>(definitions.Count, StringComparer.Ordinal);
            foreach (DictionaryEntry entry in definitions)
            {
                if (entry.Key is string key && entry.Value is IDictionary map)
                    lookup[key] = map;
            }

            var closure = new HashSet<string>(StringComparer.Ordinal);
            var moduleNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var requiredBy = new Dictionary<string, List<string>>(StringComparer.Ordinal);
            var pending = new Stack<string>(selectedPlugins.Length);
            foreach (string id in selectedPlugins)
                pending.Push(id);

            while (pending.Count > 0)
            {
                string id = pending.Pop();
                if (!IsValidIdentifier(id) || !lookup.TryGetValue(id, out var definition))
                    throw new InvalidOperationException($"Unknown plugin '{id}'.");
                if (!closure.Add(id))
                    continue;

                if (definition.Contains("Metadata") && definition["Metadata"] != null &&
                    definition.Contains("Modules") && definition["Modules"] is IEnumerable modules)
                {
                    foreach (object item in modules)
                    {
                        if (item is string modulePath)
                        {
                            string baseName = Path.GetFileNameWithoutExtension(modulePath);
                            if (!moduleNames.Add(baseName))
                                throw new InvalidOperationException($"Module name '{baseName}' is not unique in the selected plugin composition.");
                        }
                    }
                }

                var deps = new List<string>();
                if (definition.Contains("Requires") && definition["Requires"] != null)
                {
                    var distinctDeps = new HashSet<string>(StringComparer.Ordinal);
                    object rawRequires = definition["Requires"];
                    if (rawRequires is string singleReq)
                    {
                        if (string.IsNullOrEmpty(singleReq) || !lookup.ContainsKey(singleReq))
                            throw new InvalidOperationException($"Plugin '{id}' requires missing plugin '{singleReq}'.");
                        if (distinctDeps.Add(singleReq))
                        {
                            deps.Add(singleReq);
                            pending.Push(singleReq);
                        }
                    }
                    else if (rawRequires is IEnumerable requires)
                    {
                        foreach (object reqObj in requires)
                        {
                            string req = reqObj as string;
                            if (string.IsNullOrEmpty(req) || !lookup.ContainsKey(req))
                                throw new InvalidOperationException($"Plugin '{id}' requires missing plugin '{req}'.");
                            if (distinctDeps.Add(req))
                            {
                                deps.Add(req);
                                pending.Push(req);
                            }
                        }
                    }
                }
                requiredBy[id] = deps;
            }

            var dependents = new Dictionary<string, List<string>>(closure.Count, StringComparer.Ordinal);
            var inDegree = new Dictionary<string, int>(closure.Count, StringComparer.Ordinal);
            var ready = new SortedSet<string>(StringComparer.Ordinal);
            foreach (string id in closure)
            {
                dependents[id] = new List<string>();
                int degree = requiredBy[id].Count;
                inDegree[id] = degree;
                if (degree == 0)
                    ready.Add(id);
            }
            foreach (var pair in requiredBy)
            {
                foreach (string dep in pair.Value)
                    dependents[dep].Add(pair.Key);
            }

            var ordered = new string[closure.Count];
            int count = 0;
            while (ready.Count > 0)
            {
                string current = ready.Min;
                ready.Remove(current);
                ordered[count++] = current;
                foreach (string child in dependents[current])
                {
                    int next = inDegree[child] - 1;
                    inDegree[child] = next;
                    if (next == 0)
                        ready.Add(child);
                }
            }

            if (count != closure.Count)
            {
                var blocked = new SortedSet<string>(StringComparer.Ordinal);
                foreach (var pair in inDegree)
                {
                    if (pair.Value > 0)
                        blocked.Add(pair.Key);
                }
                throw new InvalidOperationException($"Plugin dependency cycle blocks: {string.Join(", ", blocked)}.");
            }

            return ordered;
        }
    }

    /// <summary>Indexed synchronous hook registration pointing to its owning fiber and handler.</summary>
    public readonly struct PluginHookEntry
    {
        public PluginFiber Fiber { get; }
        public object Handler { get; }

        public PluginHookEntry(PluginFiber fiber, object handler)
        {
            Fiber = fiber;
            Handler = handler;
        }
    }

    /// <summary>
    /// Compiled Cordis execution fiber representing one plugin instance inside a PluginRealm.
    /// Owns a child ResourceScope, injected service view, published capabilities, hooks, and LIFO effects.
    /// </summary>
    public sealed class PluginFiber
    {
        private readonly HashSet<string> declarations;
        private readonly Dictionary<string, object> injectedServices;
        private readonly Dictionary<string, object> published = new Dictionary<string, object>(StringComparer.Ordinal);
        private readonly HashSet<string> syncHookNames = new HashSet<string>(StringComparer.Ordinal);
        private readonly HashSet<string> asyncHookNames = new HashSet<string>(StringComparer.Ordinal);
        private readonly List<object> effectUndos = new List<object>();

        public string Id { get; }
        public string OwnerId { get; set; }
        public PluginRealm Realm { get; private set; }
        public ResourceScope Scope { get; }
        public ReadOnlyDictionary<string, object> Services { get; }
        public IReadOnlyDictionary<string, object> Published => published;
        public IDictionary Items { get; }
        public object WrapperContext { get; set; }
        public string ConfigDirectory { get; set; }
        public IDictionary ConfigOrigins { get; set; }
        public bool IsTaskScope { get; set; }
        public bool IsApplying { get; set; } = true;
        public bool IsDisposed { get; private set; }

        internal PluginFiber(
            string id,
            PluginRealm realm,
            Dictionary<string, object> services,
            HashSet<string> declarations,
            ResourceScope scope,
            IDictionary items)
        {
            Id = id ?? throw new ArgumentNullException(nameof(id));
            Realm = realm ?? throw new ArgumentNullException(nameof(realm));
            injectedServices = services ?? new Dictionary<string, object>(StringComparer.Ordinal);
            Services = new ReadOnlyDictionary<string, object>(injectedServices);
            this.declarations = declarations ?? new HashSet<string>(StringComparer.Ordinal);
            Scope = scope ?? throw new ArgumentNullException(nameof(scope));
            Items = items ?? new OrderedDictionary();
        }

        public void Provide(string capability, object implementation)
        {
            if (!declarations.Contains(capability))
                throw new InvalidOperationException($"Plugin '{Id}' did not declare capability '{capability}'.");
            if (implementation == null)
                throw new InvalidOperationException($"Plugin '{Id}' cannot provide null for '{capability}'.");
            if (!published.TryAdd(capability, implementation))
                throw new InvalidOperationException($"Plugin '{Id}' already provided '{capability}'.");
        }

        public void VerifyAndPublish(ProviderRegistry registry)
        {
            foreach (string capability in declarations)
            {
                if (!published.TryGetValue(capability, out object value))
                    throw new InvalidOperationException($"Plugin '{Id}' did not provide declared capability '{capability}'.");
                registry.Register(capability, Id, value);
            }
        }

        public void RegisterHook(string name, object handler)
        {
            if (string.IsNullOrWhiteSpace(name) || handler == null)
                throw new InvalidOperationException("A hook name and handler are required.");
            Realm.AddSyncHook(name, this, handler);
            syncHookNames.Add(name);
        }

        public void RegisterAsyncHook(string name, IAsyncPluginHookHandler handler)
        {
            if (string.IsNullOrWhiteSpace(name) || handler == null)
                throw new InvalidOperationException("An async hook requires a name and a managed IAsyncPluginHookHandler.");
            Realm.AddAsyncHook(name, this, handler);
            asyncHookNames.Add(name);
        }

        public void AddEffectUndo(object undoCallback)
        {
            if (undoCallback == null)
                throw new ArgumentNullException(nameof(undoCallback));
            effectUndos.Add(undoCallback);
        }

        public string GetConfigDirectory(string pointer)
        {
            if (!string.IsNullOrEmpty(pointer) && !pointer.StartsWith('/'))
                throw new InvalidOperationException("Expected a JSON Pointer to a configuration field.");
            string current = pointer ?? string.Empty;
            while (current.Length > 0)
            {
                if (ConfigOrigins != null && ConfigOrigins.Contains(current))
                    return ConfigOrigins[current] as string;
                int slash = current.LastIndexOf('/');
                current = slash > 0 ? current.Substring(0, slash) : string.Empty;
            }
            return ConfigDirectory;
        }

        public void Close(Action<object, object> invokeUndo)
        {
            if (IsDisposed)
                return;
            IsApplying = false;
            IsDisposed = true;

            var realm = Realm;
            if (realm != null)
            {
                foreach (string hookName in syncHookNames)
                    realm.RemoveSyncHooksForFiber(hookName, this);
                foreach (string hookName in asyncHookNames)
                    realm.RemoveAsyncHooksForFiber(hookName, this);
            }
            syncHookNames.Clear();
            asyncHookNames.Clear();

            List<Exception> failures = null;
            if (invokeUndo != null)
            {
                for (int i = effectUndos.Count - 1; i >= 0; i--)
                {
                    try { invokeUndo(WrapperContext, effectUndos[i]); }
                    catch (Exception error)
                    {
                        if (failures == null)
                            failures = new List<Exception>();
                        failures.Add(error);
                    }
                }
            }
            effectUndos.Clear();

            try { Scope.Dispose(); }
            catch (Exception error)
            {
                if (failures == null)
                    failures = new List<Exception>();
                failures.Add(error);
            }

            // Release all references so escaped Context/Services views never retain services or handlers.
            injectedServices.Clear();
            published.Clear();
            Items.Clear();
            WrapperContext = null;
            ConfigOrigins = null;
            Realm = null;

            if (failures != null)
                throw new AggregateException($"Plugin '{Id}' cleanup failed.", failures);
        }
    }

    /// <summary>
    /// Hierarchical Cordis realm unifying root runtimes, named groups, selective isolate realms,
    /// and task scopes. Owns a dedicated child ResourceScope, O(1) hook indexes, and child realms.
    /// </summary>
    public sealed class PluginRealm : IDisposable
    {
        private readonly List<PluginFiber> fibers = new List<PluginFiber>();
        private readonly Dictionary<string, PluginFiber> fibersById = new Dictionary<string, PluginFiber>(StringComparer.Ordinal);
        private readonly List<PluginRealm> childList = new List<PluginRealm>();
        private readonly Dictionary<string, PluginRealm> childrenByName = new Dictionary<string, PluginRealm>(StringComparer.Ordinal);
        private readonly Dictionary<string, List<PluginHookEntry>> syncHooks = new Dictionary<string, List<PluginHookEntry>>(StringComparer.Ordinal);
        private readonly Dictionary<string, PluginHookEntry[]> syncHookCache = new Dictionary<string, PluginHookEntry[]>(StringComparer.Ordinal);
        private readonly Dictionary<string, List<(PluginFiber Fiber, AsyncPluginHookSubscription Sub)>> asyncHooks =
            new Dictionary<string, List<(PluginFiber Fiber, AsyncPluginHookSubscription Sub)>>(StringComparer.Ordinal);
        private readonly Dictionary<string, AsyncPluginHookSubscription[]> asyncHookCache =
            new Dictionary<string, AsyncPluginHookSubscription[]>(StringComparer.Ordinal);
        private readonly HashSet<string> isolatedSet;
        private AsyncPluginHookDispatcher asyncDispatcher;

        public string Name { get; }
        public PluginRealm Parent { get; private set; }
        public ResourceScope Scope { get; }
        public ProviderRegistry Registry { get; }
        public bool IsolateAll { get; }
        public bool InheritParentImplicit { get; }
        public bool IsDisposed { get; private set; }
        public IReadOnlyList<PluginFiber> Fibers => fibers;
        public IReadOnlyList<PluginRealm> Children => childList;
        public IReadOnlyCollection<string> IsolatedCapabilities =>
            isolatedSet != null ? (IReadOnlyCollection<string>)isolatedSet : Array.Empty<string>();

        public PluginRealm(
            string name,
            PluginRealm parent,
            ResourceScope parentScope,
            IEnumerable<string> isolatedCapabilities,
            bool isolateAll,
            bool inheritParentImplicit)
        {
            Name = string.IsNullOrWhiteSpace(name) ? "root" : name;
            Parent = parent;
            IsolateAll = isolateAll;
            InheritParentImplicit = inheritParentImplicit;
            if (isolatedCapabilities != null)
                isolatedSet = new HashSet<string>(isolatedCapabilities, StringComparer.Ordinal);

            var ownerScope = parentScope ?? parent?.Scope;
            Scope = ownerScope != null ? ownerScope.CreateChild("realm:" + Name) : new ResourceScope("realm:" + Name);
            Registry = new ProviderRegistry();
        }

        public bool IsCapabilityIsolated(string capability)
        {
            if (IsolateAll)
                return true;
            return isolatedSet != null && isolatedSet.Contains(capability);
        }

        public PluginFiber CreateFiber(
            string id,
            Dictionary<string, object> services,
            HashSet<string> declarations,
            IDictionary items)
        {
            EnsureOpen();
            var fiberScope = Scope.CreateChild(id);
            var fiber = new PluginFiber(id, this, services, declarations, fiberScope, items);
            fibers.Add(fiber);
            fibersById.Add(id, fiber);
            return fiber;
        }

        public PluginRealm CreateChildRealm(
            string name,
            IEnumerable<string> isolatedCapabilities,
            bool isolateAll,
            bool inheritParentImplicit)
        {
            EnsureOpen();
            if (string.IsNullOrWhiteSpace(name))
                throw new ArgumentException("A child realm name is required.", nameof(name));
            if (childrenByName.ContainsKey(name))
                throw new InvalidOperationException($"Child realm '{name}' already exists in '{Name}'.");
            var child = new PluginRealm(name, this, Scope, isolatedCapabilities, isolateAll, inheritParentImplicit);
            childrenByName.Add(name, child);
            childList.Add(child);
            return child;
        }

        public bool TryGetChild(string name, out PluginRealm child)
        {
            EnsureOpen();
            return childrenByName.TryGetValue(name, out child);
        }

        public string[] GetChildNames()
        {
            EnsureOpen();
            var names = new string[childList.Count];
            for (int i = 0; i < childList.Count; i++)
                names[i] = childList[i].Name;
            return names;
        }

        public bool TryGetFiber(string id, out PluginFiber fiber)
        {
            EnsureOpen();
            return fibersById.TryGetValue(id, out fiber);
        }

        public object GetPublishedInChain(string providerId, string capability)
        {
            EnsureOpen();
            var current = this;
            while (current != null)
            {
                if (current.fibersById.TryGetValue(providerId, out var fiber) &&
                    fiber.Published.TryGetValue(capability, out object value))
                {
                    return value;
                }
                current = current.Parent;
            }
            throw new KeyNotFoundException($"Unable to resolve inherited capability '{capability}' from '{providerId}'.");
        }

        public object ResolveHierarchical(string capability, string id)
        {
            EnsureOpen();
            if (Registry.TryResolve(capability, id, out object local))
                return local;
            if (!IsCapabilityIsolated(capability) && Parent != null && !Parent.IsDisposed)
                return Parent.ResolveHierarchical(capability, id);
            // Delegate to local Registry.Resolve for consistent KeyNotFoundException diagnostics.
            return Registry.Resolve(capability, id);
        }

        internal void AddSyncHook(string name, PluginFiber fiber, object handler)
        {
            if (!syncHooks.TryGetValue(name, out var list))
            {
                list = new List<PluginHookEntry>();
                syncHooks.Add(name, list);
            }
            list.Add(new PluginHookEntry(fiber, handler));
            syncHookCache.Remove(name);
        }

        internal void RemoveSyncHooksForFiber(string name, PluginFiber fiber)
        {
            if (!syncHooks.TryGetValue(name, out var list))
                return;
            for (int i = list.Count - 1; i >= 0; i--)
            {
                if (ReferenceEquals(list[i].Fiber, fiber))
                    list.RemoveAt(i);
            }
            if (list.Count == 0)
                syncHooks.Remove(name);
            syncHookCache.Remove(name);
        }

        public PluginHookEntry[] GetSyncHookSteps(string name)
        {
            EnsureOpen();
            if (syncHookCache.TryGetValue(name, out var cached))
                return cached;
            if (!syncHooks.TryGetValue(name, out var list) || list.Count == 0)
                return Array.Empty<PluginHookEntry>();
            var snapshot = list.ToArray();
            syncHookCache[name] = snapshot;
            return snapshot;
        }

        public string[] GetSyncHookNames()
        {
            if (IsDisposed || syncHooks.Count == 0)
                return Array.Empty<string>();
            var names = new string[syncHooks.Count];
            syncHooks.Keys.CopyTo(names, 0);
            Array.Sort(names, StringComparer.Ordinal);
            return names;
        }

        internal void AddAsyncHook(string name, PluginFiber fiber, IAsyncPluginHookHandler handler)
        {
            if (!asyncHooks.TryGetValue(name, out var list))
            {
                list = new List<(PluginFiber, AsyncPluginHookSubscription)>();
                asyncHooks.Add(name, list);
            }
            list.Add((fiber, new AsyncPluginHookSubscription(fiber.Id, handler)));
            asyncHookCache.Remove(name);
        }

        internal void RemoveAsyncHooksForFiber(string name, PluginFiber fiber)
        {
            if (!asyncHooks.TryGetValue(name, out var list))
                return;
            for (int i = list.Count - 1; i >= 0; i--)
            {
                if (ReferenceEquals(list[i].Fiber, fiber))
                    list.RemoveAt(i);
            }
            if (list.Count == 0)
                asyncHooks.Remove(name);
            asyncHookCache.Remove(name);
        }

        public AsyncPluginHookSubscription[] GetAsyncHookSteps(string name)
        {
            EnsureOpen();
            if (asyncHookCache.TryGetValue(name, out var cached))
                return cached.Length == 0 ? Array.Empty<AsyncPluginHookSubscription>() : (AsyncPluginHookSubscription[])cached.Clone();
            if (!asyncHooks.TryGetValue(name, out var list) || list.Count == 0)
                return Array.Empty<AsyncPluginHookSubscription>();
            var snapshot = new AsyncPluginHookSubscription[list.Count];
            for (int i = 0; i < list.Count; i++)
                snapshot[i] = list[i].Sub;
            asyncHookCache[name] = snapshot;
            return (AsyncPluginHookSubscription[])snapshot.Clone();
        }

        public string[] GetAsyncHookNames()
        {
            if (IsDisposed || asyncHooks.Count == 0)
                return Array.Empty<string>();
            var names = new string[asyncHooks.Count];
            asyncHooks.Keys.CopyTo(names, 0);
            Array.Sort(names, StringComparer.Ordinal);
            return names;
        }

        public AsyncPluginHookDispatcher GetOrCreateAsyncDispatcher()
        {
            EnsureOpen();
            if (asyncDispatcher == null)
            {
                asyncDispatcher = new AsyncPluginHookDispatcher();
                Scope.Own(asyncDispatcher);
            }
            return asyncDispatcher;
        }

        private void DetachChild(PluginRealm child)
        {
            if (childrenByName.TryGetValue(child.Name, out var existing) && ReferenceEquals(existing, child))
                childrenByName.Remove(child.Name);
            childList.Remove(child);
        }

        public void Close(Action<object, object> invokeUndo)
        {
            if (IsDisposed)
                return;
            IsDisposed = true;

            var parent = Parent;
            Parent = null;
            if (parent != null && !parent.IsDisposed)
                parent.DetachChild(this);

            List<Exception> failures = null;

            for (int i = childList.Count - 1; i >= 0; i--)
            {
                try { childList[i].Close(invokeUndo); }
                catch (Exception error)
                {
                    if (failures == null)
                        failures = new List<Exception>();
                    failures.Add(error);
                }
            }
            childList.Clear();
            childrenByName.Clear();

            if (asyncDispatcher != null)
            {
                try { asyncDispatcher.Dispose(); }
                catch (Exception error)
                {
                    if (failures == null)
                        failures = new List<Exception>();
                    failures.Add(error);
                }
                asyncDispatcher = null;
            }

            for (int i = fibers.Count - 1; i >= 0; i--)
            {
                try { fibers[i].Close(invokeUndo); }
                catch (Exception error)
                {
                    if (failures == null)
                        failures = new List<Exception>();
                    failures.Add(error);
                }
            }
            fibers.Clear();
            fibersById.Clear();
            syncHooks.Clear();
            syncHookCache.Clear();
            asyncHooks.Clear();
            asyncHookCache.Clear();

            Registry.Dispose();

            try { Scope.Dispose(); }
            catch (Exception error)
            {
                if (failures == null)
                    failures = new List<Exception>();
                failures.Add(error);
            }

            if (failures != null)
                throw new AggregateException("Plugin runtime cleanup failed.", failures);
        }

        public void Dispose() => Close(null);

        private void EnsureOpen()
        {
            if (IsDisposed)
                throw new ObjectDisposedException("Plugin runtime");
        }
    }
}
