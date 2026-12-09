// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq.Expressions;
using System.Management.Automation;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace Dumplings.Core
{
    // All graph transitions happen under one short lock. No PowerShell callbacks or I/O
    // run while it is held; idle workers wait without claiming dependency-blocked tasks.
    public sealed class ReadyTaskScheduler
    {
        private readonly object gate = new object();
        private readonly List<string> names;
        private readonly Dictionary<string, int> indices = new Dictionary<string, int>(StringComparer.Ordinal);
        private readonly Dictionary<string, int> depths = new Dictionary<string, int>(StringComparer.Ordinal);
        private readonly List<List<int>> children;
        private readonly List<int> remaining;
        private readonly SortedSet<int> ready = new SortedSet<int>();
        private readonly Dictionary<string, string> owners = new Dictionary<string, string>(StringComparer.Ordinal);
        private int completed;
        private int dynamicTaskCount;
        private bool cancelled;
        public int MaxDynamicTasks { get; set; } = 1024;
        public int MaxDynamicDepth { get; set; } = 4;
        public ConcurrentDictionary<string, string> States { get; } = new ConcurrentDictionary<string, string>(StringComparer.Ordinal);
        public int CompletedCount { get { lock (gate) return completed; } }
        public int DynamicTaskCount { get { lock (gate) return dynamicTaskCount; } }
        public int Count { get { lock (gate) return names.Count; } }

        public ReadyTaskScheduler(string[] taskNames, IDictionary dependencies)
        {
            names = new List<string>(taskNames.Length);
            children = new List<List<int>>(taskNames.Length);
            remaining = new List<int>(taskNames.Length);
            for (int i = 0; i < taskNames.Length; i++)
            {
                string name = taskNames[i];
                names.Add(name);
                indices.Add(name, i);
                depths[name] = 0;
                children.Add(new List<int>());
                remaining.Add(0);
                States[name] = "Pending";
            }
            for (int i = 0; i < names.Count; i++)
            {
                var seen = new HashSet<string>(StringComparer.Ordinal);
                foreach (string dependency in (IEnumerable)dependencies[names[i]])
                {
                    if (!seen.Add(dependency)) continue;
                    if (!indices.TryGetValue(dependency, out int parent)) throw new ArgumentException("Missing dependency: " + dependency);
                    children[parent].Add(i);
                    remaining[i]++;
                }
                if (remaining[i] == 0) ready.Add(i);
            }
            // Reject cycles even for direct callers that bypass the PowerShell planner.
            var counts = remaining.ToArray();
            var check = new Queue<int>(ready);
            int visited = 0;
            while (check.Count > 0)
            {
                int current = check.Dequeue();
                visited++;
                foreach (int child in children[current]) if (--counts[child] == 0) check.Enqueue(child);
            }
            if (visited != names.Count) throw new ArgumentException("The task dependency graph contains a cycle.");
        }

        public int GetDepth(string taskName)
        {
            if (string.IsNullOrEmpty(taskName)) return 0;
            lock (gate) return depths.TryGetValue(taskName, out int depth) ? depth : 0;
        }

        public void Enqueue(string name, string[] dependencies = null, string parentTask = null)
        {
            if (string.IsNullOrWhiteSpace(name)) throw new ArgumentException("Dynamic task name must be a non-empty string.", nameof(name));
            lock (gate)
            {
                if (cancelled) throw new InvalidOperationException("Cannot enqueue a dynamic task after the scheduler has been cancelled.");
                if (indices.ContainsKey(name)) throw new InvalidOperationException("A task named '" + name + "' is already scheduled.");
                if (dynamicTaskCount >= MaxDynamicTasks) throw new InvalidOperationException("Dynamic task limit (" + MaxDynamicTasks + ") exceeded.");

                int depth = (!string.IsNullOrEmpty(parentTask) && depths.TryGetValue(parentTask, out int parentDepth))
                    ? parentDepth + 1
                    : 1;
                if (depth > MaxDynamicDepth) throw new InvalidOperationException("Dynamic task spawn depth limit (" + MaxDynamicDepth + ") exceeded for '" + name + "'.");

                var seen = new HashSet<string>(StringComparer.Ordinal);
                var pendingParents = new List<int>();
                bool blocked = false;
                if (dependencies != null)
                {
                    for (int i = 0; i < dependencies.Length; i++)
                    {
                        string dep = dependencies[i];
                        if (string.IsNullOrWhiteSpace(dep) || !seen.Add(dep)) continue;
                        if (!indices.TryGetValue(dep, out int parentIdx))
                            throw new ArgumentException("Missing dependency: " + dep, nameof(dependencies));
                        string depState = States[dep];
                        if (depState == "Succeeded") continue;
                        if (depState == "Pending" || depState == "Running") pendingParents.Add(parentIdx);
                        else blocked = true;
                    }
                }

                int index = names.Count;
                names.Add(name);
                indices.Add(name, index);
                depths[name] = depth;
                children.Add(new List<int>());
                remaining.Add(blocked ? 0 : pendingParents.Count);
                dynamicTaskCount++;

                if (blocked)
                {
                    States[name] = "Blocked";
                    completed++;
                }
                else
                {
                    States[name] = "Pending";
                    for (int i = 0; i < pendingParents.Count; i++) children[pendingParents[i]].Add(index);
                    if (pendingParents.Count == 0) ready.Add(index);
                }

                Monitor.PulseAll(gate);
            }
        }

        public string TryAcquire(string worker)
        {
            lock (gate)
            {
                if (owners.ContainsKey(worker)) throw new InvalidOperationException("Worker already owns a task.");
                if (cancelled || completed >= names.Count || ready.Count == 0) return null;
                int index = ready.Min;
                ready.Remove(index);
                string name = names[index];
                States[name] = "Running";
                owners.Add(worker, name);
                return name;
            }
        }

        public string Acquire(string worker)
        {
            lock (gate)
            {
                if (owners.ContainsKey(worker)) throw new InvalidOperationException("Worker already owns a task.");
                while (!cancelled && completed < names.Count)
                {
                    if (ready.Count > 0)
                    {
                        int index = ready.Min;
                        ready.Remove(index);
                        string name = names[index];
                        States[name] = "Running";
                        owners.Add(worker, name);
                        return name;
                    }
                    Monitor.Wait(gate);
                }
                return null;
            }
        }

        public bool Complete(string worker, string task, string outcome)
        {
            if (outcome != "Succeeded" && outcome != "Failed" && outcome != "Skipped") throw new ArgumentException("Invalid task outcome.");
            lock (gate)
            {
                if (!owners.TryGetValue(worker, out string owned) || owned != task) return false;
                owners.Remove(worker);
                Finish(indices[task], outcome);
                Monitor.PulseAll(gate);
                return true;
            }
        }

        private void Finish(int index, string outcome)
        {
            States[names[index]] = outcome;
            completed++;
            var failed = new Queue<int>();
            foreach (int child in children[index])
            {
                if (States[names[child]] != "Pending") continue;
                if (outcome != "Succeeded") failed.Enqueue(child);
                else if (--remaining[child] == 0) ready.Add(child);
            }
            // Failure propagation is iterative, so long chains cannot exhaust the stack.
            while (failed.Count > 0)
            {
                int child = failed.Dequeue();
                if (States[names[child]] != "Pending") continue;
                States[names[child]] = "Blocked";
                completed++;
                ready.Remove(child);
                foreach (int descendant in children[child]) failed.Enqueue(descendant);
            }
        }

        public string GetActiveTask(string worker)
        {
            if (string.IsNullOrEmpty(worker)) return null;
            lock (gate)
            {
                return owners.TryGetValue(worker, out string task) ? task : null;
            }
        }

        public void FailWorker(string worker)
        {
            lock (gate)
            {
                if (owners.TryGetValue(worker, out string task))
                {
                    owners.Remove(worker);
                    Finish(indices[task], "Failed");
                }
                Monitor.PulseAll(gate);
            }
        }

        public void Cancel()
        {
            lock (gate)
            {
                cancelled = true;
                foreach (string name in names)
                {
                    if (States[name] == "Running") { States[name] = "Failed"; completed++; }
                    else if (States[name] == "Pending") { States[name] = "Blocked"; completed++; }
                }
                ready.Clear();
                owners.Clear();
                Monitor.PulseAll(gate);
            }
        }
    }

    public sealed class PerformanceMeasurement
    {
        public string Stage { get; set; }
        public long Count { get; set; }
        public double Milliseconds { get; set; }
    }

    // Aggregate fixed stages and bounded tables registered by trusted metric owners.
    // Recording takes a bucket number, never a label derived from measured data.
    public sealed class PerformanceRecorder
    {
        private sealed class Timing
        {
            public long Count;
            public double Milliseconds;

            public void Add(double elapsed)
            {
                Count++;
                Milliseconds += elapsed;
            }
        }

        public sealed class Breakdown
        {
            private readonly PerformanceRecorder recorder;
            private readonly string stage;
            private readonly string labelColumn;
            private readonly string[] labels;
            private readonly Timing[] timings;

            internal Breakdown(PerformanceRecorder recorder, string stage, string labelColumn, string[] labels)
            {
                this.recorder = recorder;
                this.stage = stage;
                this.labelColumn = labelColumn;
                this.labels = (string[])labels.Clone();
                timings = new Timing[labels.Length];
            }

            internal bool Matches(string stage, string labelColumn, string[] labels)
            {
                if (this.stage != stage || this.labelColumn != labelColumn || this.labels.Length != labels.Length) return false;
                for (int i = 0; i < labels.Length; i++) if (this.labels[i] != labels[i]) return false;
                return true;
            }

            public void Record(int bucket, long startedAt)
            {
                if ((uint)bucket >= (uint)labels.Length) throw new ArgumentOutOfRangeException(nameof(bucket));
                double elapsed = GetMilliseconds(startedAt);
                lock (recorder.gate)
                {
                    Accumulate(recorder.values, stage, elapsed);
                    if (timings[bucket] == null) timings[bucket] = new Timing();
                    timings[bucket].Add(elapsed);
                }
            }

            internal Dictionary<string, object>[] Snapshot()
            {
                var rows = new List<Dictionary<string, object>>();
                for (int i = 0; i < labels.Length; i++)
                {
                    Timing timing = timings[i];
                    if (timing == null) continue;
                    rows.Add(new Dictionary<string, object> {
                        { labelColumn, labels[i] }, { "Count", timing.Count }, { "Milliseconds", timing.Milliseconds }
                    });
                }
                return rows.ToArray();
            }
        }

        private readonly object gate = new object();
        private readonly SortedDictionary<string, Timing> values = new SortedDictionary<string, Timing>(StringComparer.Ordinal);
        private readonly SortedDictionary<string, Breakdown> breakdowns = new SortedDictionary<string, Breakdown>(StringComparer.OrdinalIgnoreCase);
        private readonly HashSet<string> stages = new HashSet<string>(new[] {
            "Startup", "Planning", "Imports", "TaskExecution", "QueueWait", "Shutdown"
        }, StringComparer.Ordinal);
        private const int MaxStages = 64;

        private static bool IsValidStageName(string stage)
        {
            if (string.IsNullOrEmpty(stage) || stage.Length > 64) return false;
            char first = stage[0];
            if (!((first >= 'A' && first <= 'Z') || (first >= 'a' && first <= 'z'))) return false;
            for (int i = 1; i < stage.Length; i++)
            {
                char ch = stage[i];
                bool ok = (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '.' || ch == '_' || ch == '-';
                if (!ok) return false;
            }
            return true;
        }

        /// <summary>Register a bounded, sanitized plugin-owned performance stage name.</summary>
        public void RegisterStage(string stage)
        {
            if (!IsValidStageName(stage)) throw new ArgumentException("Invalid performance stage name.");
            lock (gate)
            {
                if (stages.Contains(stage)) return;
                if (stages.Count >= MaxStages) throw new InvalidOperationException("Too many registered performance stages.");
                stages.Add(stage);
            }
        }

        /// <summary>Register multiple plugin-owned performance stage names.</summary>
        public void RegisterStages(string[] stageNames)
        {
            if (stageNames == null) return;
            foreach (string stage in stageNames) RegisterStage(stage);
        }

        private static double GetMilliseconds(long startedAt) => (Stopwatch.GetTimestamp() - startedAt) * 1000.0 / Stopwatch.Frequency;

        private static void Accumulate(SortedDictionary<string, Timing> measurements, string label, double elapsed)
        {
            if (!measurements.TryGetValue(label, out Timing value)) measurements.Add(label, value = new Timing());
            value.Add(elapsed);
        }

        public void Record(string stage, long startedAt)
        {
            double elapsed = GetMilliseconds(startedAt);
            lock (gate)
            {
                if (!stages.Contains(stage)) throw new ArgumentException("Unknown performance stage.");
                Accumulate(values, stage, elapsed);
            }
        }

        // Only trusted plugin code registers an output section and its fixed labels.
        // Worker runspaces registering the same contract obtain the same counter.
        public Breakdown RegisterBreakdown(string stage, string section, string labelColumn, string[] labels)
        {
            if (string.IsNullOrWhiteSpace(section) || string.IsNullOrWhiteSpace(labelColumn) ||
                StringComparer.OrdinalIgnoreCase.Equals(labelColumn, "Count") || StringComparer.OrdinalIgnoreCase.Equals(labelColumn, "Milliseconds"))
                throw new ArgumentException("Invalid performance breakdown columns.");
            if (labels == null || labels.Length == 0 || labels.Length > 64) throw new ArgumentException("Invalid performance breakdown size.");
            lock (gate)
            {
                if (!stages.Contains(stage)) throw new ArgumentException("Unknown performance stage.");
                if (breakdowns.TryGetValue(section, out Breakdown breakdown))
                {
                    if (!breakdown.Matches(stage, labelColumn, labels)) throw new ArgumentException("Conflicting performance breakdown registration.");
                    return breakdown;
                }
                if (breakdowns.Count >= MaxStages) throw new InvalidOperationException("Too many performance breakdowns.");
                var distinct = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (string label in labels)
                    if (string.IsNullOrWhiteSpace(label) || !distinct.Add(label)) throw new ArgumentException("Invalid performance breakdown labels.");
                breakdowns.Add(section, breakdown = new Breakdown(this, stage, labelColumn, labels));
                return breakdown;
            }
        }
        public PerformanceMeasurement[] Snapshot()
        {
            lock (gate)
            {
                var result = new PerformanceMeasurement[values.Count];
                int i = 0;
                foreach (var pair in values)
                    result[i++] = new PerformanceMeasurement { Stage = pair.Key, Count = pair.Value.Count, Milliseconds = pair.Value.Milliseconds };
                return result;
            }
        }

        public SortedDictionary<string, Dictionary<string, object>[]> SnapshotBreakdowns()
        {
            lock (gate)
            {
                var result = new SortedDictionary<string, Dictionary<string, object>[]>(StringComparer.OrdinalIgnoreCase);
                foreach (var pair in breakdowns)
                {
                    var rows = pair.Value.Snapshot();
                    if (rows.Length > 0) result.Add(pair.Key, rows);
                }
                return result;
            }
        }
    }

    /// <summary>
    /// Thread-safe, runspace-free observer registry for worker task start and completion notifications.
    /// Allows host plugins (such as telemetry) to observe task execution across worker threads without
    /// coupling Core to any specific plugin.
    /// </summary>
    public sealed class TaskExecutionObserverRegistry
    {
        private sealed class ObserverEntry
        {
            public readonly Action<string, string, long> OnStart;
            public readonly Action<string, string, string, long> OnComplete;

            public ObserverEntry(Action<string, string, long> onStart, Action<string, string, string, long> onComplete)
            {
                OnStart = onStart;
                OnComplete = onComplete;
            }
        }

        private sealed class Subscription : IDisposable
        {
            private readonly TaskExecutionObserverRegistry _owner;
            private readonly ObserverEntry _entry;
            private int _disposed;

            public Subscription(TaskExecutionObserverRegistry owner, ObserverEntry entry)
            {
                _owner = owner;
                _entry = entry;
            }

            public void Dispose()
            {
                if (Interlocked.Exchange(ref _disposed, 1) == 0)
                {
                    _owner.Unregister(_entry);
                }
            }
        }

        private readonly object _gate = new object();
        private volatile ObserverEntry[] _entries = Array.Empty<ObserverEntry>();

        public int Count => _entries.Length;

        public IDisposable Register(
            Action<string, string, long> onStart,
            Action<string, string, string, long> onComplete)
        {
            if (onStart == null && onComplete == null)
            {
                throw new ArgumentException("At least one task observer callback must be provided.");
            }

            var entry = new ObserverEntry(onStart, onComplete);
            lock (_gate)
            {
                var current = _entries;
                var next = new ObserverEntry[current.Length + 1];
                if (current.Length > 0)
                {
                    Array.Copy(current, next, current.Length);
                }
                next[current.Length] = entry;
                _entries = next;
            }

            return new Subscription(this, entry);
        }

        private void Unregister(ObserverEntry target)
        {
            lock (_gate)
            {
                var current = _entries;
                int index = Array.IndexOf(current, target);
                if (index < 0)
                {
                    return;
                }

                if (current.Length == 1)
                {
                    _entries = Array.Empty<ObserverEntry>();
                    return;
                }

                var next = new ObserverEntry[current.Length - 1];
                if (index > 0)
                {
                    Array.Copy(current, 0, next, 0, index);
                }
                if (index < current.Length - 1)
                {
                    Array.Copy(current, index + 1, next, index, current.Length - index - 1);
                }
                _entries = next;
            }
        }

        public void NotifyStart(string taskName, string workerName, long startedTimestamp)
        {
            var snapshot = _entries;
            if (snapshot.Length == 0)
            {
                return;
            }

            for (int i = 0; i < snapshot.Length; i++)
            {
                var cb = snapshot[i].OnStart;
                if (cb == null) continue;
                try { cb(taskName, workerName, startedTimestamp); }
                catch { }
            }
        }

        public void NotifyComplete(string taskName, string workerName, string outcome, long startedTimestamp)
        {
            var snapshot = _entries;
            if (snapshot.Length == 0)
            {
                return;
            }

            for (int i = 0; i < snapshot.Length; i++)
            {
                var cb = snapshot[i].OnComplete;
                if (cb == null) continue;
                try { cb(taskName, workerName, outcome, startedTimestamp); }
                catch { }
            }
        }
    }

    /// <summary>
    /// Compiled data-cloning, preset-merging, audit-redaction, and task-snapshot helpers
    /// replacing hot recursive PowerShell loops in Core libraries.
    /// </summary>
    public static class CoreDataHelper
    {
        private sealed class ReferenceEqualityComparer : IEqualityComparer<object>
        {
            public static readonly ReferenceEqualityComparer Instance = new ReferenceEqualityComparer();

            bool IEqualityComparer<object>.Equals(object x, object y) => ReferenceEquals(x, y);

            int IEqualityComparer<object>.GetHashCode(object obj) => RuntimeHelpers.GetHashCode(obj);
        }

        private static object Unwrap(object value)
        {
            if (value is PSObject pso && !(pso.BaseObject is PSCustomObject))
                return pso.BaseObject;
            return value;
        }

        private static bool IsWireSafeScalar(object raw, bool wireSafe)
        {
            if (raw is string || raw is bool || raw is char
                || raw is byte || raw is sbyte || raw is short || raw is ushort
                || raw is int || raw is uint || raw is long || raw is ulong
                || raw is float || raw is double || raw is decimal
                || raw is DateTime || raw is TimeSpan || raw is Guid
                || raw is Uri || raw is Version)
            {
                return true;
            }
            if (!wireSafe && (raw is DateTimeOffset || raw is Enum))
                return true;
            return false;
        }

        private static bool IsUnsupportedCustomMember(PSMemberInfo member, bool allowNoteProperty)
        {
            if (!member.IsInstance) return false;
            switch (member.MemberType)
            {
                case PSMemberTypes.NoteProperty:
                    return !allowNoteProperty;
                case PSMemberTypes.ScriptProperty:
                case PSMemberTypes.AliasProperty:
                case PSMemberTypes.CodeProperty:
                case PSMemberTypes.ScriptMethod:
                case PSMemberTypes.CodeMethod:
                case PSMemberTypes.PropertySet:
                    return true;
                default:
                    return false;
            }
        }

        private static PSObject ClonePSCustomObject(PSObject pso, HashSet<object> visiting, bool strict, string path, int depth, int maxDepth, bool wireSafe)
        {
            if (!visiting.Add(pso))
                throw new InvalidOperationException(strict
                    ? $"Circular reference detected in payload at '{path}'."
                    : "Circular reference detected while copying configuration.");
            try
            {
                if (strict)
                {
                    foreach (PSMemberInfo member in pso.Members)
                    {
                        if (IsUnsupportedCustomMember(member, allowNoteProperty: true))
                        {
                            throw new InvalidOperationException(
                                $"Payload at '{path}' contains unsupported member '{member.Name}' ({member.MemberType}).");
                        }
                    }
                }

                var copy = new PSObject();
                if (!strict)
                {
                    copy.TypeNames.Clear();
                    foreach (string typeName in pso.TypeNames)
                    {
                        if (!string.IsNullOrEmpty(typeName))
                            copy.TypeNames.Add(typeName);
                    }
                }
                foreach (PSPropertyInfo prop in pso.Properties)
                {
                    if (prop.MemberType != PSMemberTypes.NoteProperty) continue;
                    if (prop is PSNoteProperty note)
                    {
                        object clonedValue = strict
                            ? CopyDetachedPayloadInternal(note.Value, $"{path}.{note.Name}", depth + 1, maxDepth, wireSafe, visiting)
                            : CopyConfigurationInternal(note.Value, visiting);
                        copy.Properties.Add(new PSNoteProperty(note.Name, clonedValue));
                    }
                }
                return copy;
            }
            finally
            {
                visiting.Remove(pso);
            }
        }

        private static List<PSNoteProperty> GetInstanceNoteProperties(PSObject pso)
        {
            List<PSNoteProperty> notes = null;
            foreach (PSMemberInfo member in pso.Members)
            {
                if (!member.IsInstance) continue;
                if (member is PSNoteProperty note)
                {
                    if (notes == null) notes = new List<PSNoteProperty>();
                    notes.Add(note);
                }
            }
            return notes;
        }

        private static object CopyConfigurationInternal(object value, HashSet<object> visiting)
        {
            if (value == null) return null;

            if (value is PSObject pso)
            {
                if (pso.BaseObject is PSCustomObject)
                    return ClonePSCustomObject(pso, visiting, strict: false, path: "$", depth: 0, maxDepth: int.MaxValue, wireSafe: false);

                List<PSNoteProperty> notes = GetInstanceNoteProperties(pso);
                object copiedBase = CopyConfigurationInternal(pso.BaseObject, visiting);
                if (notes == null || notes.Count == 0)
                    return copiedBase;

                if (!visiting.Add(pso))
                    throw new InvalidOperationException("Circular reference detected while copying configuration.");
                try
                {
                    object detachedBase = copiedBase;
                    if (detachedBase is ValueType)
                    {
                        // Force a distinct heap box so PowerShell's ConditionalWeakTable for ETS instance
                        // members cannot alias the original boxed scalar (even for immutable primitives).
                        Array boxArr = Array.CreateInstance(detachedBase.GetType(), 1);
                        boxArr.SetValue(detachedBase, 0);
                        detachedBase = boxArr.GetValue(0);
                    }
                    else if (detachedBase is string s)
                    {
                        detachedBase = new string(s.ToCharArray());
                    }
                    var wrapped = detachedBase != null ? new PSObject(detachedBase) : new PSObject();
                    for (int i = 0; i < notes.Count; i++)
                    {
                        PSNoteProperty note = notes[i];
                        wrapped.Properties.Add(new PSNoteProperty(note.Name, CopyConfigurationInternal(note.Value, visiting)));
                    }
                    return wrapped;
                }
                finally
                {
                    visiting.Remove(pso);
                }
            }

            if (value is IDictionary dict)
            {
                if (!visiting.Add(dict))
                    throw new InvalidOperationException("Circular reference detected while copying configuration.");
                try
                {
                    var copy = new OrderedDictionary(dict.Count, StringComparer.OrdinalIgnoreCase);
                    IDictionaryEnumerator en = dict.GetEnumerator();
                    while (en.MoveNext())
                        copy[en.Key] = CopyConfigurationInternal(en.Value, visiting);
                    return copy;
                }
                finally
                {
                    visiting.Remove(dict);
                }
            }

            if (value is IList list)
            {
                if (!visiting.Add(list))
                    throw new InvalidOperationException("Circular reference detected while copying configuration.");
                try
                {
                    var copy = new object[list.Count];
                    for (int i = 0; i < list.Count; i++)
                        copy[i] = CopyConfigurationInternal(list[i], visiting);
                    return copy;
                }
                finally
                {
                    visiting.Remove(list);
                }
            }

            return value;
        }

        /// <summary>Deep-copies dictionaries, lists, and PSCustomObject note-property graphs into detached copies.</summary>
        public static object CopyConfiguration(object value)
        {
            return CopyConfigurationInternal(value, new HashSet<object>(ReferenceEqualityComparer.Instance));
        }

        /// <summary>PSObject-preserving overload so PowerShell does not unwrap decorated top-level wrappers before cloning.</summary>
        public static object CopyConfigurationPreservingWrapper(PSObject value)
        {
            return CopyConfigurationInternal(value, new HashSet<object>(ReferenceEqualityComparer.Instance));
        }

        private static object CopyDetachedPayloadInternal(object value, string path, int depth, int maxDepth, bool wireSafe, HashSet<object> visiting)
        {
            if (depth > maxDepth)
                throw new InvalidOperationException($"Payload at '{path}' exceeds maximum nesting depth of {maxDepth}.");
            if (value == null) return null;

            object raw = value;
            if (value is PSObject pso)
            {
                if (pso.BaseObject is PSCustomObject)
                    return ClonePSCustomObject(pso, visiting, strict: true, path: path, depth: depth, maxDepth: maxDepth, wireSafe: wireSafe);

                // Inspect custom instance members BEFORE unwrapping; decorated wrappers on scalars/collections
                // are not safely preserved across CLIXML or plain-data boundaries.
                foreach (PSMemberInfo member in pso.Members)
                {
                    if (IsUnsupportedCustomMember(member, allowNoteProperty: false))
                    {
                        throw new InvalidOperationException(
                            $"Payload at '{path}' has unsupported decorated member '{member.Name}' ({member.MemberType}) on type '{pso.BaseObject?.GetType().FullName ?? "null"}'.");
                    }
                }
                raw = pso.BaseObject;
                if (raw == null) return null;
            }

            if (IsWireSafeScalar(raw, wireSafe))
                return raw;

            if (raw is IDictionary dict)
            {
                if (!visiting.Add(dict))
                    throw new InvalidOperationException($"Circular reference detected in payload at '{path}'.");
                try
                {
                    var copy = new OrderedDictionary(dict.Count, StringComparer.OrdinalIgnoreCase);
                    IDictionaryEnumerator en = dict.GetEnumerator();
                    while (en.MoveNext())
                    {
                        if (en.Key == null)
                            throw new InvalidOperationException($"Payload dictionary at '{path}' contains a null key.");
                        object keyObj = Unwrap(en.Key);
                        if (!(keyObj is string) && !IsWireSafeScalar(keyObj, wireSafe))
                        {
                            throw new InvalidOperationException(
                                $"Payload dictionary at '{path}' has unsupported key type '{keyObj?.GetType().FullName ?? "null"}'.");
                        }
                        if (copy.Contains(keyObj))
                        {
                            throw new InvalidOperationException(
                                $"Payload dictionary at '{path}' contains keys that collide case-insensitively on '{keyObj}'.");
                        }
                        string keyText = Convert.ToString(keyObj, CultureInfo.InvariantCulture) ?? string.Empty;
                        copy.Add(keyObj, CopyDetachedPayloadInternal(en.Value, $"{path}.{keyText}", depth + 1, maxDepth, wireSafe, visiting));
                    }
                    return copy;
                }
                finally
                {
                    visiting.Remove(dict);
                }
            }

            if (raw is Array arr)
            {
                if (arr.Rank != 1)
                {
                    throw new InvalidOperationException(
                        $"Payload at '{path}' uses unsupported multi-dimensional array type '{arr.GetType().FullName}'.");
                }
                if (!visiting.Add(arr))
                    throw new InvalidOperationException($"Circular reference detected in payload at '{path}'.");
                try
                {
                    var copy = new object[arr.Length];
                    for (int i = 0; i < arr.Length; i++)
                        copy[i] = CopyDetachedPayloadInternal(arr.GetValue(i), $"{path}[{i}]", depth + 1, maxDepth, wireSafe, visiting);
                    return copy;
                }
                finally
                {
                    visiting.Remove(arr);
                }
            }

            if (raw is IList list)
            {
                if (!visiting.Add(list))
                    throw new InvalidOperationException($"Circular reference detected in payload at '{path}'.");
                try
                {
                    var copy = new object[list.Count];
                    for (int i = 0; i < list.Count; i++)
                        copy[i] = CopyDetachedPayloadInternal(list[i], $"{path}[{i}]", depth + 1, maxDepth, wireSafe, visiting);
                    return copy;
                }
                finally
                {
                    visiting.Remove(list);
                }
            }

            throw new InvalidOperationException(
                $"Payload at '{path}' has unsupported type '{raw.GetType().FullName}'. Only detached dictionaries, lists, PSCustomObject note-property graphs, and wire-safe scalars are supported.");
        }

        /// <summary>
        /// Strictly validates and deep-copies a bounded, wire-safe payload graph for dynamic tasks
        /// and cross-process task data exports without invoking script or property getters.
        /// </summary>
        public static object CopyDetachedPayload(object value, string rootPath = "$", int maxDepth = 32, bool wireSafe = true)
        {
            string effectiveRoot = string.IsNullOrWhiteSpace(rootPath) ? "$" : rootPath;
            int effectiveMaxDepth = maxDepth > 0 ? maxDepth : 32;
            return CopyDetachedPayloadInternal(value, effectiveRoot, 0, effectiveMaxDepth, wireSafe, new HashSet<object>(ReferenceEqualityComparer.Instance));
        }

        /// <summary>PSObject-preserving overload so PowerShell does not unwrap decorated top-level wrappers before validation.</summary>
        public static object CopyDetachedPayloadPreservingWrapper(PSObject value, string rootPath = "$", int maxDepth = 32, bool wireSafe = true)
        {
            string effectiveRoot = string.IsNullOrWhiteSpace(rootPath) ? "$" : rootPath;
            int effectiveMaxDepth = maxDepth > 0 ? maxDepth : 32;
            return CopyDetachedPayloadInternal(value, effectiveRoot, 0, effectiveMaxDepth, wireSafe, new HashSet<object>(ReferenceEqualityComparer.Instance));
        }

        /// <summary>
        /// Deep-merges overlay into target, replacing scalars and arrays and tracking RFC 6901
        /// JSON-Pointer origin directories in origins.
        /// </summary>
        public static void MergePresetMap(IDictionary target, IDictionary overlay, IDictionary origins, string directory, string pointer)
        {
            if (target == null || overlay == null) return;
            string basePointer = pointer ?? string.Empty;
            bool hasDirectory = !string.IsNullOrEmpty(directory);
            IDictionaryEnumerator en = overlay.GetEnumerator();
            while (en.MoveNext())
            {
                object key = en.Key;
                object rawValue = Unwrap(en.Value);
                string keyText = Convert.ToString(key) ?? string.Empty;
                string escaped = (keyText.IndexOf('~') >= 0 || keyText.IndexOf('/') >= 0)
                    ? keyText.Replace("~", "~0").Replace("/", "~1")
                    : keyText;
                string childPointer = basePointer + "/" + escaped;

                if (rawValue is IDictionary overlayChild)
                {
                    object existing = Unwrap(target[key]);
                    IDictionary targetChild = existing as IDictionary;
                    if (targetChild == null)
                    {
                        targetChild = new OrderedDictionary(overlayChild.Count, StringComparer.OrdinalIgnoreCase);
                        target[key] = targetChild;
                        if (origins != null) origins.Remove(childPointer);
                    }
                    MergePresetMap(targetChild, overlayChild, origins, directory, childPointer);
                }
                else
                {
                    target[key] = CopyConfiguration(en.Value);
                    if (origins != null)
                    {
                        if (origins.Count > 0)
                        {
                            string prefix = childPointer + "/";
                            List<object> toRemove = null;
                            foreach (object prevKey in origins.Keys)
                            {
                                if (prevKey is string prevStr && prevStr.StartsWith(prefix, StringComparison.Ordinal))
                                {
                                    if (toRemove == null) toRemove = new List<object>();
                                    toRemove.Add(prevKey);
                                }
                            }
                            if (toRemove != null)
                            {
                                for (int i = 0; i < toRemove.Count; i++)
                                    origins.Remove(toRemove[i]);
                            }
                        }
                        if (hasDirectory) origins[childPointer] = directory;
                        else origins.Remove(childPointer);
                    }
                }
            }
        }

        /// <summary>Produces a deep copy of a preset configuration tree with secret keys redacted.</summary>
        public static object RedactAuditValue(object value, Regex secretPattern)
        {
            object raw = Unwrap(value);
            if (raw == null) return null;
            if (raw is IDictionary dict)
            {
                var copy = new OrderedDictionary(dict.Count, StringComparer.OrdinalIgnoreCase);
                IDictionaryEnumerator en = dict.GetEnumerator();
                while (en.MoveNext())
                {
                    string keyText = Convert.ToString(en.Key) ?? string.Empty;
                    copy[keyText] = (secretPattern != null && secretPattern.IsMatch(keyText))
                        ? "[REDACTED]"
                        : RedactAuditValue(en.Value, secretPattern);
                }
                return copy;
            }
            if (raw is IList list)
            {
                var items = new object[list.Count];
                for (int i = 0; i < list.Count; i++)
                    items[i] = RedactAuditValue(list[i], secretPattern);
                return items;
            }
            return value;
        }

        /// <summary>Copies detached, data-only snapshot values while stripping PSObject metadata and callbacks.</summary>
        public static object CopySnapshotValue(object value, int maxDepth = 32)
        {
            return CopySnapshotCore(value, 0, maxDepth);
        }

        private static object CopySnapshotCore(object value, int depth, int maxDepth)
        {
            if (value == null || depth > maxDepth) return null;
            if (value is PSObject pso)
            {
                object baseObj = pso.BaseObject;
                if (baseObj is PSCustomObject)
                {
                    var copy = new OrderedDictionary(StringComparer.OrdinalIgnoreCase);
                    foreach (PSPropertyInfo property in pso.Properties)
                    {
                        if (property.MemberType == PSMemberTypes.NoteProperty)
                            copy[property.Name] = CopySnapshotCore(property.Value, depth + 1, maxDepth);
                    }
                    return copy;
                }
                value = baseObj;
                if (value == null) return null;
            }
            if (value is IDictionary dict)
            {
                var copy = new OrderedDictionary(dict.Count, StringComparer.OrdinalIgnoreCase);
                IDictionaryEnumerator en = dict.GetEnumerator();
                while (en.MoveNext())
                    copy[Convert.ToString(en.Key) ?? string.Empty] = CopySnapshotCore(en.Value, depth + 1, maxDepth);
                return copy;
            }
            if (value is IList list)
            {
                var copy = new object[list.Count];
                for (int i = 0; i < list.Count; i++)
                    copy[i] = CopySnapshotCore(list[i], depth + 1, maxDepth);
                return copy;
            }
            Type type = value.GetType();
            if (type.IsPrimitive || type.IsEnum || value is string || value is decimal ||
                value is DateTime || value is DateTimeOffset || value is TimeSpan || value is Guid ||
                value is Uri || value is Version)
            {
                return value;
            }
            return null;
        }
    }

    public sealed class TaskDependencySortResult
    {
        public string[] TaskNames { get; }
        public Dictionary<string, List<string>> Dependents { get; }

        public TaskDependencySortResult(string[] taskNames, Dictionary<string, List<string>> dependents)
        {
            TaskNames = taskNames;
            Dependents = dependents;
        }
    }

    /// <summary>
    /// Fast filesystem Config.yaml discovery, compiled YamlDotNet document reading, and wave-ordered Kahn topological sorting for tasks.
    /// </summary>
    public static class TaskDependencyPlanner
    {
        private static readonly object yamlInitLock = new object();
        private static volatile bool yamlInitialized;
        private static Type yamlMappingType;
        private static Type yamlSequenceType;
        private static Type yamlScalarType;
        private static Func<object> createYamlStream;
        private static Action<object, TextReader> loadYamlStream;
        private static Func<object, IList> getYamlDocuments;
        private static Func<object, object> getYamlRootNode;
        private static Func<object, IEnumerable> getYamlMappingChildren;
        private static Func<object, IList> getYamlSequenceChildren;
        private static Func<object, string> getYamlScalarValue;
        private static Func<object, string> getYamlScalarTag;
        private static Func<object, int> getYamlScalarStyle;
        private static Func<object, object> getYamlPairKey;
        private static Func<object, object> getYamlPairValue;

        public static bool IsYamlFastInitialized => yamlInitialized;

        /// <summary>
        /// Binds compiled Expression delegates to powershell-yaml's YamlDotNet YamlStream type across its AssemblyLoadContext.
        /// </summary>
        public static void InitializeYamlFast(Type yamlStreamType)
        {
            if (yamlStreamType == null) throw new ArgumentNullException(nameof(yamlStreamType));
            if (yamlInitialized) return;
            lock (yamlInitLock)
            {
                if (yamlInitialized) return;
                Assembly asm = yamlStreamType.Assembly;
                yamlMappingType = asm.GetType("YamlDotNet.RepresentationModel.YamlMappingNode", true);
                yamlSequenceType = asm.GetType("YamlDotNet.RepresentationModel.YamlSequenceNode", true);
                yamlScalarType = asm.GetType("YamlDotNet.RepresentationModel.YamlScalarNode", true);
                Type docType = asm.GetType("YamlDotNet.RepresentationModel.YamlDocument", true);
                Type nodeType = asm.GetType("YamlDotNet.RepresentationModel.YamlNode", true);

                createYamlStream = Expression.Lambda<Func<object>>(Expression.New(yamlStreamType)).Compile();

                ParameterExpression streamParam = Expression.Parameter(typeof(object), "s");
                ParameterExpression readerParam = Expression.Parameter(typeof(TextReader), "r");
                MethodInfo loadMethod = yamlStreamType.GetMethod("Load", new[] { typeof(TextReader) });
                if (loadMethod == null)
                    throw new MissingMethodException(yamlStreamType.FullName, "Load(TextReader)");
                loadYamlStream = Expression.Lambda<Action<object, TextReader>>(
                    Expression.Call(Expression.Convert(streamParam, yamlStreamType), loadMethod, readerParam),
                    streamParam, readerParam).Compile();

                getYamlDocuments = BuildPropertyGetter<IList>(yamlStreamType, "Documents");
                getYamlRootNode = BuildPropertyGetter<object>(docType, "RootNode");
                getYamlMappingChildren = BuildPropertyGetter<IEnumerable>(yamlMappingType, "Children");
                getYamlSequenceChildren = BuildPropertyGetter<IList>(yamlSequenceType, "Children");
                getYamlScalarValue = BuildPropertyGetter<string>(yamlScalarType, "Value");

                // YamlDotNet 16 TagName struct throws on .Value when IsEmpty or IsNonSpecific.
                ParameterExpression pScalar = Expression.Parameter(typeof(object), "n");
                MemberExpression tagProp = Expression.Property(Expression.Convert(pScalar, yamlScalarType), "Tag");
                Expression tagExpr;
                if (tagProp.Type == typeof(string))
                {
                    tagExpr = tagProp;
                }
                else
                {
                    ParameterExpression tagVar = Expression.Variable(tagProp.Type, "tag");
                    PropertyInfo isEmptyProp = tagProp.Type.GetProperty("IsEmpty");
                    PropertyInfo isNonSpecificProp = tagProp.Type.GetProperty("IsNonSpecific");
                    Expression emptyCheck = null;
                    if (isEmptyProp != null) emptyCheck = Expression.Property(tagVar, isEmptyProp);
                    if (isNonSpecificProp != null)
                    {
                        Expression nonSpec = Expression.Property(tagVar, isNonSpecificProp);
                        emptyCheck = emptyCheck == null ? nonSpec : Expression.OrElse(emptyCheck, nonSpec);
                    }
                    Expression valueExpr = Expression.Property(tagVar, "Value");
                    tagExpr = Expression.Block(
                        new[] { tagVar },
                        Expression.Assign(tagVar, tagProp),
                        emptyCheck != null
                            ? (Expression)Expression.Condition(emptyCheck, Expression.Constant(null, typeof(string)), valueExpr)
                            : valueExpr);
                }
                getYamlScalarTag = Expression.Lambda<Func<object, string>>(tagExpr, pScalar).Compile();

                // YamlDotNet.Core.ScalarStyle.Plain == 1
                MemberExpression styleProp = Expression.Property(Expression.Convert(pScalar, yamlScalarType), "Style");
                getYamlScalarStyle = Expression.Lambda<Func<object, int>>(Expression.Convert(styleProp, typeof(int)), pScalar).Compile();

                Type kvType = typeof(KeyValuePair<,>).MakeGenericType(nodeType, nodeType);
                getYamlPairKey = BuildPropertyGetter<object>(kvType, "Key");
                getYamlPairValue = BuildPropertyGetter<object>(kvType, "Value");

                yamlInitialized = true;
            }
        }

        private static Func<object, TResult> BuildPropertyGetter<TResult>(Type declaringType, string propertyName)
        {
            ParameterExpression p = Expression.Parameter(typeof(object), "o");
            MemberExpression prop = Expression.Property(Expression.Convert(p, declaringType), propertyName);
            Expression body = typeof(TResult).IsAssignableFrom(prop.Type) ? (Expression)prop : Expression.Convert(prop, typeof(TResult));
            return Expression.Lambda<Func<object, TResult>>(body, p).Compile();
        }

        /// <summary>
        /// Parses a YAML string matching powershell-yaml -Ordered -AllDocuments semantics:
        /// single mapping -> OrderedDictionary, single sequence -> List&lt;object&gt;, multi-document -> object[].
        /// </summary>
        public static object ParseYamlDocument(string yaml)
        {
            if (!yamlInitialized) throw new InvalidOperationException("YamlDotNet fast parser is not initialized.");
            if (string.IsNullOrEmpty(yaml)) return null;
            using (var reader = new StringReader(yaml))
            {
                return ReadYamlFromReader(reader);
            }
        }

        /// <summary>Streams a YAML file directly from disk through YamlDotNet without allocating an intermediate file string.</summary>
        public static object ReadYamlDocumentFile(string path)
        {
            if (!yamlInitialized) throw new InvalidOperationException("YamlDotNet fast parser is not initialized.");
            if (string.IsNullOrWhiteSpace(path)) throw new ArgumentException("YAML file path is required.", nameof(path));
            using (var reader = new StreamReader(path, Encoding.UTF8, true))
            {
                return ReadYamlFromReader(reader);
            }
        }

        /// <summary>Bulk-reads selected task Config.yaml files into a task-name dictionary in compiled C#.</summary>
        public static Dictionary<string, object> ReadTaskConfigDocuments(IDictionary<string, string> configPaths, IEnumerable<string> taskNames)
        {
            if (!yamlInitialized) throw new InvalidOperationException("YamlDotNet fast parser is not initialized.");
            if (configPaths == null) throw new ArgumentNullException(nameof(configPaths));
            if (taskNames == null) throw new ArgumentNullException(nameof(taskNames));

            var results = new Dictionary<string, object>(StringComparer.Ordinal);
            foreach (string taskName in taskNames)
            {
                if (results.ContainsKey(taskName)) continue;
                if (!configPaths.TryGetValue(taskName, out string configPath))
                    throw new KeyNotFoundException("The selected task '" + taskName + "' does not exist");
                results[taskName] = ReadYamlDocumentFile(configPath);
            }
            return results;
        }

        private static object ReadYamlFromReader(TextReader reader)
        {
            object stream = createYamlStream();
            loadYamlStream(stream, reader);
            IList docs = getYamlDocuments(stream);
            int count = docs.Count;
            if (count == 0) return null;
            if (count == 1) return ConvertYamlNode(getYamlRootNode(docs[0]));
            var multi = new object[count];
            for (int i = 0; i < count; i++)
                multi[i] = ConvertYamlNode(getYamlRootNode(docs[i]));
            return multi;
        }

        private static object ConvertYamlNode(object node)
        {
            if (node == null) return null;
            Type t = node.GetType();
            if (t == yamlMappingType)
            {
                IEnumerable children = getYamlMappingChildren(node);
                int cap = children is ICollection col ? col.Count : 8;
                var dict = new OrderedDictionary(cap, StringComparer.OrdinalIgnoreCase);
                foreach (object pair in children)
                {
                    object keyNode = getYamlPairKey(pair);
                    string key = keyNode.GetType() == yamlScalarType ? (getYamlScalarValue(keyNode) ?? string.Empty) : keyNode.ToString();
                    dict[key] = ConvertYamlNode(getYamlPairValue(pair));
                }
                return dict;
            }
            if (t == yamlSequenceType)
            {
                IList children = getYamlSequenceChildren(node);
                int count = children.Count;
                var list = new List<object>(count);
                for (int i = 0; i < count; i++)
                    list.Add(ConvertYamlNode(children[i]));
                return list;
            }
            if (t == yamlScalarType)
            {
                return ConvertYamlScalar(node);
            }
            return null;
        }

        private static object ConvertYamlScalar(object node)
        {
            string val = getYamlScalarValue(node);
            if (val == null) return null;

            string tag = getYamlScalarTag(node);
            if (!string.IsNullOrEmpty(tag))
            {
                switch (tag)
                {
                    case "tag:yaml.org,2002:str": return val;
                    case "tag:yaml.org,2002:null": return null;
                    case "tag:yaml.org,2002:bool":
                        if (bool.TryParse(val, out bool b)) return b;
                        throw new FormatException("failed to parse scalar as boolean: " + val);
                    case "tag:yaml.org,2002:int":
                        if (val.Length > 2 && val[0] == '0')
                        {
                            if (val[1] == 'o')
                            {
                                long o = Convert.ToInt64(val.Substring(2), 8);
                                return (o >= int.MinValue && o <= int.MaxValue) ? (object)(int)o : o;
                            }
                            if (val[1] == 'x')
                            {
                                long x = Convert.ToInt64(val.Substring(2), 16);
                                return (x >= int.MinValue && x <= int.MaxValue) ? (object)(int)x : x;
                            }
                        }
                        if (BigInteger.TryParse(val, NumberStyles.Float | NumberStyles.Integer, CultureInfo.InvariantCulture, out BigInteger bi))
                        {
                            if (bi >= int.MinValue && bi <= int.MaxValue) return (int)bi;
                            if (bi >= long.MinValue && bi <= long.MaxValue) return (long)bi;
                            return bi;
                        }
                        throw new FormatException("failed to parse scalar as integer: " + val);
                    case "tag:yaml.org,2002:float":
                        if (string.Equals(val, ".inf", StringComparison.OrdinalIgnoreCase) || string.Equals(val, "+.inf", StringComparison.OrdinalIgnoreCase))
                            return double.PositiveInfinity;
                        if (string.Equals(val, "-.inf", StringComparison.OrdinalIgnoreCase))
                            return double.NegativeInfinity;
                        if (decimal.TryParse(val, NumberStyles.Float, CultureInfo.InvariantCulture, out decimal dec))
                            return dec;
                        throw new FormatException("failed to parse scalar as decimal: " + val);
                    case "tag:yaml.org,2002:timestamp":
                        if (DateTime.TryParse(val, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out DateTime dt))
                            return dt.Kind == DateTimeKind.Unspecified ? DateTime.SpecifyKind(dt, DateTimeKind.Utc) : dt;
                        throw new FormatException("failed to parse scalar as DateTime: " + val);
                }
            }

            // YamlDotNet.Core.ScalarStyle.Plain == 1
            if (getYamlScalarStyle(node) == 1)
            {
                if (val.Length == 0 || val == "~" || val == "null" || val == "Null" || val == "NULL") return null;
                if (bool.TryParse(val, out bool b)) return b;
                char first = val[0];
                if ((first >= '0' && first <= '9') || first == '-' || first == '+' || first == '.')
                {
                    if (int.TryParse(val, NumberStyles.Integer, CultureInfo.InvariantCulture, out int i32)) return i32;
                    if (long.TryParse(val, NumberStyles.Integer, CultureInfo.InvariantCulture, out long i64)) return i64;
                    if (BigInteger.TryParse(val, NumberStyles.Float | NumberStyles.Integer, CultureInfo.InvariantCulture, out BigInteger bi))
                    {
                        if (bi >= int.MinValue && bi <= int.MaxValue) return (int)bi;
                        if (bi >= long.MinValue && bi <= long.MaxValue) return (long)bi;
                        return bi;
                    }
                    if (decimal.TryParse(val, NumberStyles.Float, CultureInfo.InvariantCulture, out decimal dec)) return dec;
                    if (double.TryParse(val, NumberStyles.Float, CultureInfo.InvariantCulture, out double dbl)) return dbl;
                }
            }

            return val;
        }

        /// <summary>Scans immediate task subdirectories (and root) for Config.yaml without enumerating sibling files.</summary>
        public static Dictionary<string, string> ScanTaskConfigPaths(string taskDirectory)
        {
            if (string.IsNullOrWhiteSpace(taskDirectory) || !Directory.Exists(taskDirectory))
                throw new DirectoryNotFoundException("Task directory does not exist: " + taskDirectory);

            var result = new Dictionary<string, string>(StringComparer.Ordinal);
            string rootConfig = Path.Combine(taskDirectory, "Config.yaml");
            if (File.Exists(rootConfig))
            {
                string rootName = Path.GetFileName(Path.TrimEndingDirectorySeparator(taskDirectory));
                if (!string.IsNullOrEmpty(rootName))
                    result.TryAdd(rootName, rootConfig);
            }
            foreach (string dir in Directory.EnumerateDirectories(taskDirectory))
            {
                string configPath = Path.Combine(dir, "Config.yaml");
                if (!File.Exists(configPath)) continue;
                string name = Path.GetFileName(dir);
                if (!result.TryAdd(name, configPath))
                    throw new InvalidOperationException("Duplicate task name found: " + name);
            }
            return result;
        }

        /// <summary>Computes deterministic wave-sorted topological order and rejects dependency cycles.</summary>
        public static TaskDependencySortResult SortPlan(ICollection<string> selectedTasks, IDictionary<string, string[]> dependencies)
        {
            if (selectedTasks == null) throw new ArgumentNullException(nameof(selectedTasks));
            if (dependencies == null) throw new ArgumentNullException(nameof(dependencies));

            var dependents = new Dictionary<string, List<string>>(selectedTasks.Count, StringComparer.Ordinal);
            var remaining = new Dictionary<string, int>(selectedTasks.Count, StringComparer.Ordinal);
            foreach (string task in selectedTasks)
            {
                dependents[task] = new List<string>();
                remaining[task] = dependencies[task].Length;
            }
            foreach (string task in selectedTasks)
            {
                string[] deps = dependencies[task];
                for (int i = 0; i < deps.Length; i++)
                    dependents[deps[i]].Add(task);
            }

            var ordered = new List<string>(selectedTasks.Count);
            var ready = new List<string>();
            foreach (var pair in remaining)
            {
                if (pair.Value == 0) ready.Add(pair.Key);
            }
            ready.Sort(StringComparer.Ordinal);

            while (remaining.Count > 0)
            {
                if (ready.Count == 0)
                {
                    var stuck = new List<string>(remaining.Keys);
                    stuck.Sort(StringComparer.Ordinal);
                    throw new InvalidOperationException("A task dependency cycle was detected among: " + string.Join(", ", stuck));
                }

                var nextReady = new List<string>();
                for (int i = 0; i < ready.Count; i++)
                {
                    string readyTask = ready[i];
                    ordered.Add(readyTask);
                    remaining.Remove(readyTask);
                    List<string> children = dependents[readyTask];
                    for (int j = 0; j < children.Count; j++)
                    {
                        string child = children[j];
                        int next = remaining[child] - 1;
                        remaining[child] = next;
                        if (next == 0) nextReady.Add(child);
                    }
                }
                nextReady.Sort(StringComparer.Ordinal);
                ready = nextReady;
            }

            return new TaskDependencySortResult(ordered.ToArray(), dependents);
        }
    }
}
