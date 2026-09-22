// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;

namespace Dumplings.Core
{
    // All graph transitions happen under one short lock. No PowerShell callbacks or I/O
    // run while it is held; idle workers wait without claiming dependency-blocked tasks.
    public sealed class ReadyTaskScheduler
    {
        private readonly object gate = new object();
        private readonly string[] names;
        private readonly Dictionary<string, int> indices = new Dictionary<string, int>(StringComparer.Ordinal);
        private readonly List<int>[] children;
        private readonly int[] remaining;
        private readonly SortedSet<int> ready = new SortedSet<int>();
        private readonly Dictionary<string, string> owners = new Dictionary<string, string>(StringComparer.Ordinal);
        private int completed;
        private bool cancelled;
        public ConcurrentDictionary<string, string> States { get; } = new ConcurrentDictionary<string, string>(StringComparer.Ordinal);
        public int CompletedCount { get { lock (gate) return completed; } }
        public int Count => names.Length;

        public ReadyTaskScheduler(string[] taskNames, IDictionary dependencies)
        {
            names = (string[])taskNames.Clone();
            children = new List<int>[names.Length];
            remaining = new int[names.Length];
            for (int i = 0; i < names.Length; i++)
            {
                indices.Add(names[i], i);
                children[i] = new List<int>();
                States[names[i]] = "Pending";
            }
            for (int i = 0; i < names.Length; i++)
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
            var counts = (int[])remaining.Clone();
            var check = new Queue<int>(ready);
            int visited = 0;
            while (check.Count > 0)
            {
                int current = check.Dequeue();
                visited++;
                foreach (int child in children[current]) if (--counts[child] == 0) check.Enqueue(child);
            }
            if (visited != names.Length) throw new ArgumentException("The task dependency graph contains a cycle.");
        }

        public string Acquire(string worker)
        {
            lock (gate)
            {
                if (owners.ContainsKey(worker)) throw new InvalidOperationException("Worker already owns a task.");
                while (!cancelled && completed < names.Length)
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

    // Aggregate only allowlisted stage names. Caller URLs, tokens and error messages
    // cannot become metric labels, and memory is bounded independently of task count.
    public sealed class PerformanceRecorder
    {
        private readonly object gate = new object();
        private readonly Dictionary<string, PerformanceMeasurement> values = new Dictionary<string, PerformanceMeasurement>(StringComparer.Ordinal);
        private static readonly HashSet<string> stages = new HashSet<string>(new[] {
            "Startup", "Planning", "Imports", "TaskExecution", "QueueWait", "Download", "Hash", "Parsing", "Manifest", "Shutdown"
        }, StringComparer.Ordinal);
        public void Record(string stage, long startedAt)
        {
            if (!stages.Contains(stage)) throw new ArgumentException("Unknown performance stage.");
            double elapsed = (Stopwatch.GetTimestamp() - startedAt) * 1000.0 / Stopwatch.Frequency;
            lock (gate)
            {
                if (!values.TryGetValue(stage, out PerformanceMeasurement value))
                    values.Add(stage, value = new PerformanceMeasurement { Stage = stage });
                value.Count++;
                value.Milliseconds += elapsed;
            }
        }
        public PerformanceMeasurement[] Snapshot()
        {
            lock (gate)
            {
                var result = new List<PerformanceMeasurement>();
                foreach (var value in values.Values)
                    result.Add(new PerformanceMeasurement { Stage = value.Stage, Count = value.Count, Milliseconds = value.Milliseconds });
                result.Sort((a, b) => StringComparer.Ordinal.Compare(a.Stage, b.Stage));
                return result.ToArray();
            }
        }
    }
}
