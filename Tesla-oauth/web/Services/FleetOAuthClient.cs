using System.Net;
using System.Text.Json;
using Microsoft.AspNetCore.WebUtilities;

namespace TeslaOAuth.Web.Services;

public sealed class FleetTokens(string accessToken, string refreshToken, int expiresIn)
{
    public string AccessToken { get; } = accessToken;
    public string RefreshToken { get; } = refreshToken;
    public int ExpiresIn { get; } = expiresIn;
}

public sealed class FleetOAuthClient(HttpClient client, FleetOptions settings)
{
    private static readonly Uri TokenEndpoint = new("https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3/token");

    public string AuthorizeUrl(string state) => QueryHelpers.AddQueryString(
        "https://auth.tesla.com/oauth2/v3/authorize", new Dictionary<string, string?>
        {
            ["client_id"] = settings.ClientId,
            ["redirect_uri"] = settings.RedirectUri.AbsoluteUri,
            ["response_type"] = "code",
            ["scope"] = "openid offline_access vehicle_device_data",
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
            if (root.TryGetProperty("scope", out var scope) && scope.ValueKind != JsonValueKind.Null
                && (scope.ValueKind != JsonValueKind.String || !scope.GetString()!.Split(' ').Contains("vehicle_device_data")))
            {
                return null;
            }

            var accessToken = access.GetString();
            var refreshToken = refresh.GetString();
            return !string.IsNullOrWhiteSpace(accessToken) && !string.IsNullOrWhiteSpace(refreshToken)
                ? new FleetTokens(accessToken, refreshToken, expiresIn)
                : null;
        }
        catch (Exception error) when (error is HttpRequestException or OperationCanceledException or JsonException or IOException)
        {
            // 不傳回上游原始錯誤，避免其中的授權碼或憑證出現在頁面與日誌。
            return null;
        }
    }
}
