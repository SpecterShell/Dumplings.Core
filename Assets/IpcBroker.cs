// SPDX-License-Identifier: Apache-2.0
using System;
using System.Collections.Concurrent;
using System.IO;
using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Dumplings.Core
{
    /// <summary>One authenticated RPC request awaiting execution on the coordinator runspace.</summary>
    public sealed class CoordinatorRpcRequest
    {
        private readonly TaskCompletionSource<CoordinatorRpcResponse> _tcs;
        // 0 = Pending, 1 = Executing, 2 = Abandoned
        private int _lifecycleState;

        internal CoordinatorRpcRequest(string method, string paramsJson, DateTimeOffset deadlineUtc, TaskCompletionSource<CoordinatorRpcResponse> tcs)
        {
            Method = method;
            ParamsJson = paramsJson;
            DeadlineUtc = deadlineUtc;
            _tcs = tcs;
        }

        public string Method { get; }
        public string ParamsJson { get; }
        public DateTimeOffset DeadlineUtc { get; }

        public bool IsExpiredOrAbandoned =>
            Volatile.Read(ref _lifecycleState) == 2 || DateTimeOffset.UtcNow >= DeadlineUtc;

        /// <summary>
        /// Atomically transitions a pending request to Executing only if it has not been abandoned
        /// and its admission deadline has not elapsed. Returns false when the handler must not run.
        /// </summary>
        public bool TryBeginExecution()
        {
            if (DateTimeOffset.UtcNow >= DeadlineUtc)
            {
                MarkAbandoned("Coordinator RPC request expired before handler execution.");
                return false;
            }
            return Interlocked.CompareExchange(ref _lifecycleState, 1, 0) == 0;
        }

        internal void MarkAbandoned(string reason)
        {
            Interlocked.CompareExchange(ref _lifecycleState, 2, 0);
            _tcs.TrySetResult(new CoordinatorRpcResponse(false, null, reason));
        }

        public void CompleteSuccess(string resultJson)
        {
            _tcs.TrySetResult(new CoordinatorRpcResponse(true, resultJson, null));
        }

        public void CompleteError(string errorMessage)
        {
            _tcs.TrySetResult(new CoordinatorRpcResponse(false, null, string.IsNullOrWhiteSpace(errorMessage) ? "Coordinator RPC handler failed." : errorMessage));
        }
    }

    internal readonly struct CoordinatorRpcResponse
    {
        public readonly bool Ok;
        public readonly string ResultJson;
        public readonly string Error;

        public CoordinatorRpcResponse(bool ok, string resultJson, string error)
        {
            Ok = ok;
            ResultJson = resultJson;
            Error = error;
        }
    }

    /// <summary>
    /// Cross-platform local NamedPipeServerStream RPC server owned by the coordinator process.
    /// Uses PipeOptions.CurrentUserOnly, a per-run random auth token, newline-delimited bounded UTF-8 JSON framing,
    /// synchronous initial listener creation, explicit per-request admission deadlines, and non-blocking draining.
    /// </summary>
    public sealed class CoordinatorIpcServer : IDisposable
    {
        private const int MaxFrameChars = 4 * 1024 * 1024;
        private const int DefaultRequestTimeoutMs = 15000;
        private const int MaxRequestTimeoutMs = 30000;
        private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);

        private readonly byte[] _authTokenBytes;
        private readonly CancellationTokenSource _shutdown = new CancellationTokenSource();
        private readonly ConcurrentQueue<CoordinatorRpcRequest> _pending = new ConcurrentQueue<CoordinatorRpcRequest>();
        private readonly ManualResetEventSlim _wake = new ManualResetEventSlim(false);
        private readonly Task _acceptLoop;
        private int _disposed;

        public string PipeName { get; }
        public string AuthToken { get; }

        public CoordinatorIpcServer()
        {
            byte[] tokenRaw = RandomNumberGenerator.GetBytes(16);
            AuthToken = Convert.ToHexString(tokenRaw);
            _authTokenBytes = Utf8NoBom.GetBytes(AuthToken);

            // Keep pipe name short (<= 32 chars) to leave maximum headroom under Unix sun_path limits.
            string suffix = Convert.ToHexString(RandomNumberGenerator.GetBytes(4)).ToLowerInvariant();
            PipeName = $"dumplings-{Environment.ProcessId}-{suffix}";

            // Create the initial server pipe synchronously so platform/path/permission errors surface
            // immediately before any child worker is launched.
            NamedPipeServerStream initialServer = CreateServerStream();
            _acceptLoop = Task.Run(() => AcceptLoopAsync(initialServer, _shutdown.Token));
        }

        private NamedPipeServerStream CreateServerStream()
        {
            return new NamedPipeServerStream(
                PipeName,
                PipeDirection.InOut,
                NamedPipeServerStream.MaxAllowedServerInstances,
                PipeTransmissionMode.Byte,
                PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
        }

        public bool WaitForRequest(int millisecondsTimeout)
        {
            if (Volatile.Read(ref _disposed) != 0) return false;
            if (!_pending.IsEmpty) return true;
            bool signaled = _wake.Wait(millisecondsTimeout);
            if (signaled && _pending.IsEmpty) _wake.Reset();
            return !_pending.IsEmpty;
        }

        public bool TryDequeueRequest(out CoordinatorRpcRequest request)
        {
            if (_pending.TryDequeue(out request))
            {
                if (_pending.IsEmpty) _wake.Reset();
                return true;
            }
            _wake.Reset();
            return false;
        }

        private async Task AcceptLoopAsync(NamedPipeServerStream initialServer, CancellationToken ct)
        {
            NamedPipeServerStream server = initialServer;
            while (!ct.IsCancellationRequested)
            {
                try
                {
                    if (server == null)
                        server = CreateServerStream();

                    await server.WaitForConnectionAsync(ct).ConfigureAwait(false);
                    var connected = server;
                    server = null;
                    _ = Task.Run(() => HandleClientAsync(connected, ct), CancellationToken.None);
                }
                catch (OperationCanceledException)
                {
                    server?.Dispose();
                    break;
                }
                catch (ObjectDisposedException)
                {
                    server?.Dispose();
                    break;
                }
                catch (Exception)
                {
                    server?.Dispose();
                    server = null;
                    if (ct.IsCancellationRequested) break;
                    try { await Task.Delay(25, ct).ConfigureAwait(false); } catch { break; }
                }
            }
        }

        private async Task HandleClientAsync(NamedPipeServerStream pipe, CancellationToken ct)
        {
            using (pipe)
            {
                try
                {
                    using var readCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    readCts.CancelAfter(TimeSpan.FromMilliseconds(MaxRequestTimeoutMs));

                    using var reader = new StreamReader(pipe, Utf8NoBom, detectEncodingFromByteOrderMarks: false, bufferSize: 4096, leaveOpen: true);
                    using var writer = new StreamWriter(pipe, Utf8NoBom, bufferSize: 4096, leaveOpen: true) { NewLine = "\n", AutoFlush = true };

                    string line;
                    try
                    {
                        line = await ReadBoundedLineAsync(reader, MaxFrameChars, readCts.Token).ConfigureAwait(false);
                    }
                    catch (InvalidOperationException ex)
                    {
                        await WriteResponseAsync(writer, new CoordinatorRpcResponse(false, null, ex.Message), readCts.Token).ConfigureAwait(false);
                        return;
                    }
                    catch (InvalidDataException)
                    {
                        // Truncated frame (EOF without newline); peer already closed write side.
                        return;
                    }
                    if (string.IsNullOrEmpty(line)) return;

                    string token = null;
                    string method = null;
                    string paramsJson = null;
                    int timeoutMs = DefaultRequestTimeoutMs;

                    try
                    {
                        using JsonDocument doc = JsonDocument.Parse(line);
                        JsonElement root = doc.RootElement;
                        if (root.ValueKind != JsonValueKind.Object)
                        {
                            await WriteResponseAsync(writer, new CoordinatorRpcResponse(false, null, "Malformed coordinator RPC frame."), readCts.Token).ConfigureAwait(false);
                            return;
                        }
                        if (root.TryGetProperty("token", out JsonElement tokEl) && tokEl.ValueKind == JsonValueKind.String)
                            token = tokEl.GetString();
                        if (root.TryGetProperty("method", out JsonElement methEl) && methEl.ValueKind == JsonValueKind.String)
                            method = methEl.GetString();
                        if (root.TryGetProperty("paramsJson", out JsonElement pEl) && pEl.ValueKind == JsonValueKind.String)
                            paramsJson = pEl.GetString();
                        if (root.TryGetProperty("timeoutMs", out JsonElement tEl) && tEl.ValueKind == JsonValueKind.Number && tEl.TryGetInt32(out int parsedTimeout))
                            timeoutMs = Math.Clamp(parsedTimeout, 100, MaxRequestTimeoutMs);
                    }
                    catch (JsonException)
                    {
                        await WriteResponseAsync(writer, new CoordinatorRpcResponse(false, null, "Invalid JSON in coordinator RPC request."), readCts.Token).ConfigureAwait(false);
                        return;
                    }

                    if (!ValidateToken(token))
                    {
                        await WriteResponseAsync(writer, new CoordinatorRpcResponse(false, null, "Unauthorized coordinator RPC request."), readCts.Token).ConfigureAwait(false);
                        return;
                    }
                    if (string.IsNullOrWhiteSpace(method))
                    {
                        await WriteResponseAsync(writer, new CoordinatorRpcResponse(false, null, "Coordinator RPC request requires a method name."), readCts.Token).ConfigureAwait(false);
                        return;
                    }

                    DateTimeOffset deadlineUtc = DateTimeOffset.UtcNow.AddMilliseconds(timeoutMs);
                    var tcs = new TaskCompletionSource<CoordinatorRpcResponse>(TaskCreationOptions.RunContinuationsAsynchronously);
                    var req = new CoordinatorRpcRequest(method, paramsJson, deadlineUtc, tcs);
                    _pending.Enqueue(req);
                    _wake.Set();

                    using var waitCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    waitCts.CancelAfter(TimeSpan.FromMilliseconds(timeoutMs));

                    CoordinatorRpcResponse response;
                    try
                    {
                        response = await tcs.Task.WaitAsync(waitCts.Token).ConfigureAwait(false);
                    }
                    catch (OperationCanceledException)
                    {
                        req.MarkAbandoned("Coordinator RPC request timed out or coordinator is shutting down.");
                        response = new CoordinatorRpcResponse(false, null, "Coordinator RPC request timed out or coordinator is shutting down.");
                    }

                    if (pipe.IsConnected)
                    {
                        await WriteResponseAsync(writer, response, readCts.Token).ConfigureAwait(false);
                    }
                }
                catch (IOException)
                {
                    // Client process exited or was hard-killed mid-request; drop cleanly.
                }
                catch (OperationCanceledException)
                {
                    // Coordinator shutting down or request timed out.
                }
                catch (ObjectDisposedException)
                {
                }
            }
        }

        private bool ValidateToken(string candidate)
        {
            if (string.IsNullOrEmpty(candidate)) return false;
            byte[] candidateBytes = Utf8NoBom.GetBytes(candidate);
            if (candidateBytes.Length != _authTokenBytes.Length) return false;
            return CryptographicOperations.FixedTimeEquals(candidateBytes, _authTokenBytes);
        }

        internal static async Task<string> ReadBoundedLineAsync(StreamReader reader, int maxChars, CancellationToken ct)
        {
            var sb = new StringBuilder();
            var buf = new char[1];
            while (true)
            {
                int read = await reader.ReadAsync(buf.AsMemory(0, 1), ct).ConfigureAwait(false);
                if (read == 0)
                {
                    if (sb.Length == 0) return null;
                    throw new InvalidDataException("Truncated coordinator RPC frame (EOF reached before newline terminator).");
                }
                char ch = buf[0];
                if (ch == '\n')
                {
                    if (sb.Length > 0 && sb[sb.Length - 1] == '\r')
                        sb.Length -= 1;
                    return sb.ToString();
                }
                if (sb.Length >= maxChars)
                    throw new InvalidOperationException("Coordinator RPC frame exceeds maximum allowed size.");
                sb.Append(ch);
            }
        }

        private static async Task WriteResponseAsync(StreamWriter writer, CoordinatorRpcResponse response, CancellationToken ct)
        {
            string payload;
            using (var ms = new MemoryStream())
            {
                using (var jw = new Utf8JsonWriter(ms))
                {
                    jw.WriteStartObject();
                    jw.WriteBoolean("ok", response.Ok);
                    if (response.ResultJson != null)
                        jw.WriteString("resultJson", response.ResultJson);
                    if (response.Error != null)
                        jw.WriteString("error", response.Error);
                    jw.WriteEndObject();
                }
                payload = Utf8NoBom.GetString(ms.ToArray());
            }
            await writer.WriteLineAsync(payload.AsMemory(), ct).ConfigureAwait(false);
            await writer.FlushAsync(ct).ConfigureAwait(false);
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
            try { _shutdown.Cancel(); } catch { }
            while (_pending.TryDequeue(out var req))
            {
                req.MarkAbandoned("Coordinator IPC server is shutting down.");
            }
            try { _wake.Set(); } catch { }
            try { _acceptLoop.Wait(TimeSpan.FromSeconds(2)); } catch { }
            try { _wake.Dispose(); } catch { }
            try { _shutdown.Dispose(); } catch { }
        }
    }

    /// <summary>Synchronous client helper invoked by child ProcessWorker processes to call coordinator RPC handlers.</summary>
    public static class CoordinatorIpcClient
    {
        private const int MaxFrameChars = 4 * 1024 * 1024;
        private static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);

        public static string SendRequest(string pipeName, string authToken, string method, string paramsJson, int timeoutMilliseconds = 15000)
        {
            if (string.IsNullOrWhiteSpace(pipeName)) throw new ArgumentException("A pipe name is required.", nameof(pipeName));
            if (string.IsNullOrWhiteSpace(authToken)) throw new ArgumentException("An auth token is required.", nameof(authToken));
            if (string.IsNullOrWhiteSpace(method)) throw new ArgumentException("A method name is required.", nameof(method));
            int effectiveTimeout = timeoutMilliseconds > 0 ? timeoutMilliseconds : 15000;

            using var cts = new CancellationTokenSource(effectiveTimeout);
            using var client = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
            try
            {
                client.ConnectAsync(effectiveTimeout, cts.Token).GetAwaiter().GetResult();
            }
            catch (Exception ex) when (ex is TimeoutException || ex is OperationCanceledException)
            {
                throw new TimeoutException($"Timed out connecting to coordinator IPC pipe for method '{method}' after {effectiveTimeout} ms.", ex);
            }

            string frame;
            using (var ms = new MemoryStream())
            {
                using (var jw = new Utf8JsonWriter(ms))
                {
                    jw.WriteStartObject();
                    jw.WriteString("token", authToken);
                    jw.WriteString("method", method);
                    jw.WriteNumber("timeoutMs", effectiveTimeout);
                    if (paramsJson != null) jw.WriteString("paramsJson", paramsJson);
                    jw.WriteEndObject();
                }
                frame = Utf8NoBom.GetString(ms.ToArray());
            }

            using var writer = new StreamWriter(client, Utf8NoBom, bufferSize: 4096, leaveOpen: true) { NewLine = "\n", AutoFlush = true };
            using var reader = new StreamReader(client, Utf8NoBom, detectEncodingFromByteOrderMarks: false, bufferSize: 4096, leaveOpen: true);

            writer.WriteLineAsync(frame.AsMemory(), cts.Token).GetAwaiter().GetResult();
            writer.FlushAsync(cts.Token).GetAwaiter().GetResult();

            string responseLine;
            try
            {
                responseLine = CoordinatorIpcServer.ReadBoundedLineAsync(reader, MaxFrameChars, cts.Token).GetAwaiter().GetResult();
            }
            catch (OperationCanceledException ex)
            {
                throw new TimeoutException($"Timed out waiting for coordinator IPC response for method '{method}' after {effectiveTimeout} ms.", ex);
            }

            if (string.IsNullOrEmpty(responseLine))
                throw new InvalidOperationException($"Coordinator IPC closed connection without responding to method '{method}'.");

            using JsonDocument doc = JsonDocument.Parse(responseLine);
            JsonElement root = doc.RootElement;
            bool ok = root.TryGetProperty("ok", out JsonElement okEl) && okEl.ValueKind == JsonValueKind.True;
            if (!ok)
            {
                string err = root.TryGetProperty("error", out JsonElement errEl) && errEl.ValueKind == JsonValueKind.String
                    ? errEl.GetString()
                    : $"Coordinator RPC method '{method}' failed.";
                throw new InvalidOperationException(err);
            }
            return root.TryGetProperty("resultJson", out JsonElement resEl) && resEl.ValueKind == JsonValueKind.String
                ? resEl.GetString()
                : null;
        }
    }
}
