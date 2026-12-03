using System.Security.Cryptography;
using System.Text;
using Microsoft.AspNetCore.WebUtilities;

namespace TeslaOAuth.Web.Services;

public sealed class OAuthTransactions : IDisposable
{
    private readonly TimeProvider _clock;
    private readonly ITimer _timer;
    private readonly object _gate = new();
    private readonly Dictionary<string, Transaction> _entries = new(StringComparer.Ordinal);

    public OAuthTransactions(TimeProvider clock)
    {
        _clock = clock;
        _timer = clock.CreateTimer(_ => Purge(), null, TimeSpan.FromSeconds(10), TimeSpan.FromSeconds(10));
    }

    public (string BrowserId, string State)? Start()
    {
        lock (_gate)
        {
            PurgeLocked();
            if (_entries.Count >= 8) return null;
            var browserId = NewOpaqueValue();
            var state = NewOpaqueValue();
            _entries.Add(browserId, new Transaction(state, _clock.GetUtcNow().AddMinutes(10)));
            return (browserId, state);
        }
    }

    public bool ConsumeState(string browserId, string state)
    {
        lock (_gate)
        {
            PurgeLocked();
            if (!_entries.TryGetValue(browserId, out var entry) || entry.State is not { } expected
                || expected.Length != state.Length
                || !CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(expected), Encoding.UTF8.GetBytes(state)))
            {
                return false;
            }

            // 先消耗 state 再等待 Tesla；並行回呼不能再發出一次換碼請求。
            entry.State = null;
            return true;
        }
    }

    public bool Complete(string browserId, FleetTokens result)
    {
        lock (_gate)
        {
            PurgeLocked();
            if (!_entries.TryGetValue(browserId, out var entry) || entry.State is not null || entry.Result is not null)
            {
                return false;
            }
            entry.Result = result;
            entry.Deadline = _clock.GetUtcNow().AddSeconds(Math.Min(120, result.ExpiresIn));
            return true;
        }
    }

    public FleetTokens? TakeResult(string browserId)
    {
        lock (_gate)
        {
            PurgeLocked();
            if (!_entries.TryGetValue(browserId, out var entry) || entry.Result is not { } result)
            {
                return null;
            }
            _entries.Remove(browserId);
            return result;
        }
    }

    public void Cancel(string browserId)
    {
        lock (_gate) _entries.Remove(browserId);
    }

    public void Dispose()
    {
        _timer.Dispose();
        lock (_gate) _entries.Clear();
    }

    private void Purge()
    {
        lock (_gate) PurgeLocked();
    }

    private void PurgeLocked()
    {
        var now = _clock.GetUtcNow();
        foreach (var key in _entries.Where(entry => entry.Value.Deadline <= now).Select(entry => entry.Key).ToArray())
        {
            _entries.Remove(key);
        }
    }

    private static string NewOpaqueValue() => WebEncoders.Base64UrlEncode(RandomNumberGenerator.GetBytes(32));

    private sealed class Transaction(string state, DateTimeOffset deadline)
    {
        public string? State { get; set; } = state;
        public DateTimeOffset Deadline { get; set; } = deadline;
        public FleetTokens? Result { get; set; }
    }
}
