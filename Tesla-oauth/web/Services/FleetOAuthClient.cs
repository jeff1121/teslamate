using System.Net;
using System.Text.Json;
using Microsoft.AspNetCore.WebUtilities;

namespace TeslaOAuth.Web.Services;

public sealed class FleetTokens(string accessToken, string refreshToken, int expiresIn, string grantedScopes)
{
    public string AccessToken { get; } = accessToken;
    public string RefreshToken { get; } = refreshToken;
    public int ExpiresIn { get; } = expiresIn;
    public string GrantedScopes { get; } = grantedScopes;
}

public sealed class FleetOAuthClient(HttpClient client, FleetOptions settings)
{
    private const string DeviceDataScope = "vehicle_device_data";
    private const string LocationScope = "vehicle_location";
    private const string BaseScopes = $"openid offline_access {DeviceDataScope}";
    private static readonly Uri TokenEndpoint = new("https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3/token");

    public string AuthorizeUrl(string state) => QueryHelpers.AddQueryString(
        "https://auth.tesla.com/oauth2/v3/authorize", new Dictionary<string, string?>
        {
            ["client_id"] = settings.ClientId,
            ["redirect_uri"] = settings.RedirectUri.AbsoluteUri,
            ["response_type"] = "code",
            ["scope"] = settings.IncludeLocation ? $"{BaseScopes} {LocationScope}" : BaseScopes,
            ["require_requested_scopes"] = "true",
            ["state"] = state,
        });

    public async Task<FleetTokens?> ExchangeAsync(string code, CancellationToken cancellationToken)
    {
        try
        {
            using var form = new FormUrlEncodedContent(new Dictionary<string, string>
            {
                ["grant_type"] = "authorization_code",
                ["code"] = code,
                ["client_id"] = settings.ClientId,
                ["client_secret"] = settings.ClientSecret,
                ["audience"] = settings.Audience,
                ["redirect_uri"] = settings.RedirectUri.AbsoluteUri,
            });
            using var response = await client.PostAsync(TokenEndpoint, form, cancellationToken);
            if (response.StatusCode != HttpStatusCode.OK) return null;

            await using var body = await response.Content.ReadAsStreamAsync(cancellationToken);
            using var json = await JsonDocument.ParseAsync(body, cancellationToken: cancellationToken);
            var root = json.RootElement;
            if (root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("access_token", out var access) || access.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("refresh_token", out var refresh) || refresh.ValueKind != JsonValueKind.String
                || !root.TryGetProperty("expires_in", out var lifetime) || lifetime.ValueKind != JsonValueKind.Number
                || !lifetime.TryGetInt32(out var expiresIn) || expiresIn <= 0)
            {
                return null;
            }
            var accessToken = access.GetString();
            var refreshToken = refresh.GetString();
            if (string.IsNullOrWhiteSpace(accessToken) || string.IsNullOrWhiteSpace(refreshToken)) return null;

            var grantedScopes = ReadGrantedScopes(root, accessToken);
            if (!grantedScopes.Contains(DeviceDataScope, StringComparer.Ordinal)
                || (settings.IncludeLocation && !grantedScopes.Contains(LocationScope, StringComparer.Ordinal)))
            {
                return null;
            }

            return new FleetTokens(accessToken, refreshToken, expiresIn, string.Join(' ', grantedScopes));
        }
        catch (Exception error) when (error is HttpRequestException or OperationCanceledException or JsonException or IOException or FormatException)
        {
            // 不傳回上游原始錯誤，避免其中的授權碼或憑證出現在頁面與日誌。
            return null;
        }
    }

    private static string[] ReadGrantedScopes(JsonElement response, string accessToken)
    {
        if (response.TryGetProperty("scope", out var scope) && scope.ValueKind != JsonValueKind.Null)
        {
            return scope.ValueKind == JsonValueKind.String ? SplitScopes(scope) : [];
        }

        // scope 缺漏或為 null 時，只讀取固定 HTTPS 端點直接核發的權杖內的 scp。
        var parts = accessToken.Split('.', 4);
        if (parts.Length != 3 || parts.Any(string.IsNullOrEmpty)) return [];
        using var jwt = JsonDocument.Parse(WebEncoders.Base64UrlDecode(parts[1]));
        if (jwt.RootElement.ValueKind != JsonValueKind.Object || !jwt.RootElement.TryGetProperty("scp", out var claim))
        {
            return [];
        }

        if (claim.ValueKind == JsonValueKind.String) return SplitScopes(claim);
        if (claim.ValueKind != JsonValueKind.Array) return [];
        var entries = claim.EnumerateArray().ToArray();
        return entries.All(entry => entry.ValueKind == JsonValueKind.String)
            ? entries.Select(entry => entry.GetString()!).ToArray()
            : [];
    }

    private static string[] SplitScopes(JsonElement scope) =>
        scope.GetString()!.Split(' ', StringSplitOptions.RemoveEmptyEntries);
}
