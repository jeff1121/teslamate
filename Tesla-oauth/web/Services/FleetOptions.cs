using System.Security.Cryptography;
using System.Text;

namespace TeslaOAuth.Web.Services;

public sealed class FleetOptions
{
    public const string CallbackPath = "/oauth/callback";
    public const string SessionClaim = "tesla-oauth-session";
    private readonly byte[] _operatorKeyHash;

    private FleetOptions(string clientId, string clientSecret, Uri redirectUri, string audience, string operatorKey)
    {
        ClientId = clientId;
        ClientSecret = clientSecret;
        RedirectUri = redirectUri;
        Audience = audience;
        _operatorKeyHash = SHA256.HashData(Encoding.UTF8.GetBytes(operatorKey));
    }

    public string ClientId { get; }
    public string ClientSecret { get; }
    public Uri RedirectUri { get; }
    public string Audience { get; }

    public static FleetOptions Load(IConfiguration configuration)
    {
        var section = configuration.GetSection("TeslaOAuth");
        string Required(string name)
        {
            var value = section[name]?.Trim();
            return !string.IsNullOrWhiteSpace(value)
                ? value
                : throw new InvalidOperationException($"必須設定 TeslaOAuth__{name}。");
        }

        if (!Uri.TryCreate(Required("RedirectUri"), UriKind.Absolute, out var redirect)
            || redirect.Scheme != Uri.UriSchemeHttps
            || string.IsNullOrEmpty(redirect.Host)
            || !string.IsNullOrEmpty(redirect.UserInfo)
            || redirect.AbsolutePath != CallbackPath
            || !string.IsNullOrEmpty(redirect.Query)
            || !string.IsNullOrEmpty(redirect.Fragment))
        {
            throw new InvalidOperationException("回呼需為已登錄的 HTTPS /oauth/callback，且不含帳密、查詢或片段。");
        }

        var key = Required("OperatorKey");
        if (!KeyFormat(key))
        {
            throw new InvalidOperationException("請使用獨立的隨機操作者金鑰（32–128 字元，僅英數、-、_）。");
        }

        var audience = (section["Region"] ?? "na").Trim() switch
        {
            "na" => "https://fleet-api.prd.na.vn.cloud.tesla.com",
            "eu" => "https://fleet-api.prd.eu.vn.cloud.tesla.com",
            _ => throw new InvalidOperationException("TeslaOAuth__Region 只接受 na 或 eu。"),
        };
        return new FleetOptions(Required("ClientId"), Required("ClientSecret"), redirect, audience, key);
    }

    public static int ReadPort(IConfiguration configuration)
    {
        if (int.TryParse(configuration["TeslaOAuth:ListenPort"] ?? "8765", out var port) && port is > 0 and <= 65535)
        {
            return port;
        }
        throw new InvalidOperationException("TeslaOAuth__ListenPort 必須是 1 到 65535。");
    }

    public bool MatchesHost(HostString host) =>
        string.Equals(host.Host, RedirectUri.IdnHost, StringComparison.OrdinalIgnoreCase)
        && (host.Port ?? 443) == RedirectUri.Port;

    public bool MatchesOperatorKey(string? value) =>
        value is not null && KeyFormat(value)
        && CryptographicOperations.FixedTimeEquals(_operatorKeyHash, SHA256.HashData(Encoding.UTF8.GetBytes(value)));

    private static bool KeyFormat(string value) => value.Length is >= 32 and <= 128
        && value.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_');
}
