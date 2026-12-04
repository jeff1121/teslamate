using System.Collections.Concurrent;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.AspNetCore.WebUtilities;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using TeslaOAuth.Web.Services;
using Xunit;

namespace TeslaOAuth.Tests;

public sealed class OAuthFlowTests
{
    private const string ClientId = "fixture-client";
    private const string ClientSecret = "fixture-server-secret";
    private const string OperatorKey = "fixture-only-key-0123456789-abcdefghijkl";
    private const string AccessToken = "fixture-access<&";
    private const string RefreshToken = "fixture-refresh<&";
    private const string Code = "fixture + & code";
    private const string Origin = "https://oauth.example.test";
    private const string Callback = Origin + "/oauth/callback";
    private const string BaseScopes = "openid offline_access vehicle_device_data";
    private const string DefaultScopes = "openid offline_access vehicle_device_data vehicle_location";
    private const string JwtWithLocation = """{"scp":["openid","offline_access","vehicle_device_data","vehicle_location"]}""";

    [Fact]
    public async Task 首頁金鑰及防偽驗證不可略過()
    {
        await using var server = new Site();
        using var browser = server.NewBrowser();
        using var noFormToken = await browser.PostAsync("/", new FormUrlEncodedContent(new Dictionary<string, string>
        {
            ["operatorKey"] = OperatorKey,
        }));
        Assert.Equal(HttpStatusCode.BadRequest, noFormToken.StatusCode);
        Assert.Null(noFormToken.Headers.Location);

        using var wrongKey = await SubmitAsync(browser, "fixture-wrong-key-0123456789-abcdefghijkl");
        Assert.Equal(HttpStatusCode.Unauthorized, wrongKey.StatusCode);
        Assert.Null(wrongKey.Headers.Location);
        Assert.DoesNotContain("fixture-wrong-key", await wrongKey.Content.ReadAsStringAsync());
        using var queryKey = await SubmitAsync(browser, null, QueryHelpers.AddQueryString("/", "operatorKey", OperatorKey));
        Assert.Equal(HttpStatusCode.Unauthorized, queryKey.StatusCode);
        Assert.Null(queryKey.Headers.Location);
        Assert.Empty(server.Exchange.Requests);
    }

    [Fact]
    public async Task 未驗證的回呼不把查詢字串帶回登入頁()
    {
        await using var server = new Site();
        using var browser = server.NewBrowser();
        using var noCookie = await browser.GetAsync("/oauth/callback?code=fixture-sensitive-code&state=fixture-state");
        Assert.Equal(HttpStatusCode.Unauthorized, noCookie.StatusCode);
        Assert.Null(noCookie.Headers.Location);
        Assert.DoesNotContain("fixture-sensitive-code", await noCookie.Content.ReadAsStringAsync());
        Assert.Empty(server.Exchange.Requests);
        using var noResult = await browser.GetAsync("/result");
        Assert.Equal(HttpStatusCode.Unauthorized, noResult.StatusCode);
    }

    [Theory]
    [InlineData(null, "na", "https://fleet-api.prd.na.vn.cloud.tesla.com")]
    [InlineData("eu", "eu", "https://fleet-api.prd.eu.vn.cloud.tesla.com")]
    public async Task 正確授權會轉到乾淨網址且權杖與核准資訊只顯示一次(string? region, string expectedRegion,
        string expectedAudience)
    {
        const string approvedScopes = "vehicle_location vehicle_device_data user_data";
        await using var server = new Site(grantedScopes: approvedScopes, region: region);
        using var browser = server.NewBrowser();
        var state = await BeginAsync(browser);
        using var callback = await browser.GetAsync(CallbackUrl(state));
        Assert.Equal(HttpStatusCode.SeeOther, callback.StatusCode);
        Assert.Equal("/result", callback.Headers.Location?.OriginalString);
        Assert.DoesNotContain("fixture-access", await callback.Content.ReadAsStringAsync());

        var exchange = Assert.Single(server.Exchange.Requests);
        Assert.Equal("https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3/token", exchange.Uri);
        Assert.Equal("application/x-www-form-urlencoded", exchange.MediaType);
        var form = QueryHelpers.ParseQuery(exchange.Body);
        Assert.Equal("authorization_code", form["grant_type"].ToString());
        Assert.Equal(ClientId, form["client_id"].ToString());
        Assert.Equal(ClientSecret, form["client_secret"].ToString());
        Assert.Equal(Code, form["code"].ToString());
        Assert.Equal(Callback, form["redirect_uri"].ToString());
        Assert.Equal(expectedAudience, form["audience"].ToString());

        using var result = await browser.GetAsync("/result");
        Assert.Equal(HttpStatusCode.OK, result.StatusCode);
        Assert.True(result.Headers.CacheControl?.NoStore);
        Assert.Equal("no-referrer", Assert.Single(result.Headers.GetValues("Referrer-Policy")));
        var html = await result.Content.ReadAsStringAsync();
        Assert.Contains("目前設定的區域（換碼請求的 Audience）", html);
        Assert.Contains($"{expectedRegion}（{expectedAudience}）", WebUtility.HtmlDecode(html));
        Assert.Contains("已核准的權限範圍", html);
        Assert.Contains(approvedScopes, html);
        Assert.Contains("3600 秒", WebUtility.HtmlDecode(html));
        Assert.Contains("fixture-access&lt;&amp;", html);
        Assert.Contains("fixture-refresh&lt;&amp;", html);
        Assert.DoesNotContain(ClientSecret, html);
        Assert.DoesNotContain(AccessToken, html);
        Assert.DoesNotContain("fixture-access", string.Join(' ', result.Headers.GetValues("Set-Cookie")));

        using var reload = await browser.GetAsync("/result");
        Assert.Equal(HttpStatusCode.Unauthorized, reload.StatusCode);
        Assert.DoesNotContain("fixture-refresh", await reload.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task 停用定位時不要求定位權限且可領取權杖()
    {
        await using var server = new Site(includeLocation: false, grantedScopes: BaseScopes);
        using var browser = server.NewBrowser();
        var state = await BeginAsync(browser, BaseScopes);
        using var callback = await browser.GetAsync(CallbackUrl(state));
        Assert.Equal(HttpStatusCode.SeeOther, callback.StatusCode);
        using var result = await browser.GetAsync("/result");
        Assert.Equal(HttpStatusCode.OK, result.StatusCode);
        Assert.Contains("fixture-refresh&lt;&amp;", await result.Content.ReadAsStringAsync());
    }

    [Theory]
    [InlineData(true, BaseScopes)]
    [InlineData(false, "openid offline_access vehicle_device_data_extended")]
    [InlineData(true, null)]
    public async Task 缺少必要的核准權限會清除工作階段且不顯示權杖(bool includeLocation, string? grantedScopes)
    {
        await using var server = new Site(includeLocation: includeLocation, grantedScopes: grantedScopes);
        using var browser = server.NewBrowser();
        var state = await BeginAsync(browser, includeLocation ? DefaultScopes : BaseScopes);
        using var callback = await browser.GetAsync(CallbackUrl(state));
        Assert.Equal("/result", callback.Headers.Location?.OriginalString);
        using var replay = await browser.GetAsync(CallbackUrl(state));
        Assert.Equal(HttpStatusCode.BadRequest, replay.StatusCode);
        Assert.Single(server.Exchange.Requests);

        using var result = await browser.GetAsync("/result");
        Assert.Equal(HttpStatusCode.Gone, result.StatusCode);
        Assert.True(result.Headers.CacheControl?.NoStore);
        var html = await result.Content.ReadAsStringAsync();
        Assert.DoesNotContain("fixture-access", html);
        Assert.DoesNotContain("fixture-refresh", html);
        Assert.DoesNotContain(ClientSecret, html);
        using var reload = await browser.GetAsync("/result");
        Assert.Equal(HttpStatusCode.Unauthorized, reload.StatusCode);
    }

    [Theory]
    [InlineData(JwtWithLocation, null, true, true)]
    [InlineData("""{"scp":"openid offline_access vehicle_device_data vehicle_location"}""", null, true, true)]
    [InlineData("""{"scp":["vehicle_location"]}""", null, true, false)]
    [InlineData("""{"scp":["vehicle_device_data","vehicle_location",true]}""", null, true, false)]
    [InlineData("""{"scp":["vehicle_device_data"]}""", null, false, true)]
    [InlineData(JwtWithLocation, "null", true, true)]
    [InlineData("""{"scp":["vehicle_device_data"]}""", "null", true, false)]
    [InlineData(JwtWithLocation, "42", true, false)]
    [InlineData(JwtWithLocation, "\"vehicle_device_data\"", true, false)]
    public async Task 只有未提供頂層_scope_時才查驗存取權杖的_scp(string claims, string? scopeJson,
        bool includeLocation, bool accepted)
    {
        var payload = WebEncoders.Base64UrlEncode(Encoding.UTF8.GetBytes(claims));
        var token = $"eyJhbGciOiJSUzI1NiJ9.{payload}.Zml4dHVyZS1zaWduYXR1cmU";
        await using var server = new Site(includeLocation: includeLocation, grantedScopes: null, accessToken: token,
            scopeJson: scopeJson);
        using var browser = server.NewBrowser();
        var state = await BeginAsync(browser, includeLocation ? DefaultScopes : BaseScopes);
        using var callback = await browser.GetAsync(CallbackUrl(state));
        Assert.Equal(HttpStatusCode.SeeOther, callback.StatusCode);
        using var result = await browser.GetAsync("/result");
        Assert.Equal(accepted ? HttpStatusCode.OK : HttpStatusCode.Gone, result.StatusCode);
        var html = await result.Content.ReadAsStringAsync();
        if (accepted) Assert.Contains(token, html);
        else Assert.DoesNotContain(token, html);
    }

    [Fact]
    public async Task 另一個瀏覽器不能消耗正確工作階段的_state()
    {
        await using var server = new Site();
        using var first = server.NewBrowser();
        using var second = server.NewBrowser();
        var state = await BeginAsync(first);
        await BeginAsync(second);
        using var wrongBrowser = await second.GetAsync(CallbackUrl(state));
        Assert.Equal(HttpStatusCode.BadRequest, wrongBrowser.StatusCode);
        Assert.Empty(server.Exchange.Requests);
        using var correct = await first.GetAsync(CallbackUrl(state));
        Assert.Equal(HttpStatusCode.SeeOther, correct.StatusCode);
        using var secondResult = await second.GetAsync("/result");
        Assert.Equal(HttpStatusCode.Gone, secondResult.StatusCode);
        Assert.DoesNotContain("fixture-refresh", await secondResult.Content.ReadAsStringAsync());
        using var firstResult = await first.GetAsync("/result");
        Assert.Contains("fixture-refresh", await firstResult.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task 重放回呼與並行領取不會交換或顯示兩次()
    {
        await using var server = new Site();
        using var browser = server.NewBrowser();
        var state = await BeginAsync(browser);
        using var firstCallback = await browser.GetAsync(CallbackUrl(state));
        using var replay = await browser.GetAsync(CallbackUrl(state));
        Assert.Equal(HttpStatusCode.SeeOther, firstCallback.StatusCode);
        Assert.Equal(HttpStatusCode.BadRequest, replay.StatusCode);
        Assert.Single(server.Exchange.Requests);
        var results = await Task.WhenAll(browser.GetAsync("/result"), browser.GetAsync("/result"));
        try
        {
            Assert.Single(results, result => result.StatusCode == HttpStatusCode.OK);
            var content = await Task.WhenAll(results.Select(result => result.Content.ReadAsStringAsync()));
            Assert.Single(content, html => html.Contains("fixture-access"));
        }
        finally
        {
            foreach (var result in results) result.Dispose();
        }
    }

    [Fact]
    public async Task state和待顯示結果都會過期()
    {
        await using var server = new Site();
        using var browser = server.NewBrowser();
        var state = await BeginAsync(browser);
        server.Clock.Advance(TimeSpan.FromMinutes(10));
        using var expired = await browser.GetAsync(CallbackUrl(state));
        Assert.Equal(HttpStatusCode.BadRequest, expired.StatusCode);
        Assert.Empty(server.Exchange.Requests);
        var validState = await BeginAsync(browser);
        using var exchanged = await browser.GetAsync(CallbackUrl(validState));
        Assert.Equal(HttpStatusCode.SeeOther, exchanged.StatusCode);
        server.Clock.Advance(TimeSpan.FromMinutes(2));
        using var noResult = await browser.GetAsync("/result");
        Assert.Equal(HttpStatusCode.Gone, noResult.StatusCode);
        Assert.DoesNotContain("fixture-refresh", await noResult.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task 上游錯誤不外露本文且已消耗_state()
    {
        await using var server = new Site(HttpStatusCode.BadRequest);
        using var browser = server.NewBrowser();
        var state = await BeginAsync(browser);
        using var failed = await browser.GetAsync(CallbackUrl(state));
        Assert.Equal("/result", failed.Headers.Location?.OriginalString);
        using var replay = await browser.GetAsync(CallbackUrl(state));
        Assert.Equal(HttpStatusCode.BadRequest, replay.StatusCode);
        Assert.Single(server.Exchange.Requests);
        using var result = await browser.GetAsync("/result");
        Assert.Equal(HttpStatusCode.Gone, result.StatusCode);
        Assert.DoesNotContain("fixture-private-upstream-error", await result.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task 任意_Host_或_HTTP_不會被接受或重新導向()
    {
        await using var server = new Site();
        using var browser = server.NewBrowser();
        using var http = await browser.GetAsync("http://oauth.example.test/oauth/callback?code=fixture-code");
        using var wrongHost = await browser.GetAsync("https://other.example.test/");
        Assert.Equal(HttpStatusCode.BadRequest, http.StatusCode);
        Assert.Equal(HttpStatusCode.BadRequest, wrongHost.StatusCode);
        Assert.Null(http.Headers.Location);
        Assert.Null(wrongHost.Headers.Location);
    }

    [Fact]
    public async Task 只接受回圈代理轉送的_HTTPS_標頭()
    {
        await using var site = new Site();
        var server = site.Server;
        Task<HttpContext> Forwarded(IPAddress peer) => server.SendAsync(context =>
        {
            context.Connection.RemoteIpAddress = peer;
            context.Request.Method = HttpMethods.Get;
            context.Request.Path = "/";
            context.Request.Scheme = "http";
            context.Request.Host = new HostString("oauth.example.test");
            context.Request.Headers["X-Forwarded-Proto"] = "https";
        });
        Assert.Equal((int)HttpStatusCode.BadRequest, (await Forwarded(IPAddress.Parse("192.0.2.20"))).Response.StatusCode);
        Assert.Equal((int)HttpStatusCode.OK, (await Forwarded(IPAddress.Loopback)).Response.StatusCode);
    }

    private static string CallbackUrl(string state) => QueryHelpers.AddQueryString("/oauth/callback",
        new Dictionary<string, string?> { ["state"] = state, ["code"] = Code });

    private static async Task<string> BeginAsync(HttpClient browser, string expectedScopes = DefaultScopes)
    {
        using var start = await SubmitAsync(browser, OperatorKey);
        Assert.Equal(HttpStatusCode.SeeOther, start.StatusCode);
        var url = Assert.IsType<Uri>(start.Headers.Location);
        Assert.Equal("https://auth.tesla.com/oauth2/v3/authorize", url.GetLeftPart(UriPartial.Path));
        Assert.DoesNotContain(ClientSecret, url.AbsoluteUri);
        Assert.DoesNotContain(OperatorKey, url.AbsoluteUri);
        var cookie = Assert.Single(start.Headers.GetValues("Set-Cookie"), item => item.StartsWith("__Host-TeslaOAuth="));
        Assert.Contains("secure", cookie, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("httponly", cookie, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("samesite=lax", cookie, StringComparison.OrdinalIgnoreCase);
        var query = QueryHelpers.ParseQuery(url.Query);
        Assert.Equal(expectedScopes, query["scope"].ToString());
        Assert.Equal("true", query["require_requested_scopes"].ToString());
        return Assert.IsType<string>(query["state"].FirstOrDefault());
    }

    private static async Task<HttpResponseMessage> SubmitAsync(HttpClient browser, string? key, string target = "/")
    {
        var form = await browser.GetStringAsync("/");
        var match = Regex.Match(form, "name=\"__RequestVerificationToken\"[^>]*value=\"([^\"]+)\"");
        Assert.True(match.Success, "未找到表單的防偽欄位。");
        var fields = new Dictionary<string, string>
        {
            ["__RequestVerificationToken"] = WebUtility.HtmlDecode(match.Groups[1].Value),
        };
        if (key is not null) fields["operatorKey"] = key;
        using var body = new FormUrlEncodedContent(fields);
        return await browser.PostAsync(target, body);
    }

    private sealed class Site(HttpStatusCode responseStatus = HttpStatusCode.OK, bool? includeLocation = null,
        string? grantedScopes = DefaultScopes, string accessToken = AccessToken, string? region = null,
        string? scopeJson = null) : WebApplicationFactory<Program>
    {
        public FakeClock Clock { get; } = new();
        public FakeExchange Exchange { get; } = new(responseStatus, grantedScopes, accessToken, scopeJson);

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseEnvironment("Testing");
            builder.ConfigureAppConfiguration((_, config) => config.AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["TeslaOAuth:ClientId"] = ClientId,
                ["TeslaOAuth:ClientSecret"] = ClientSecret,
                ["TeslaOAuth:OperatorKey"] = OperatorKey,
                ["TeslaOAuth:RedirectUri"] = Callback,
                ["TeslaOAuth:Region"] = region,
                ["TeslaOAuth:IncludeLocation"] = includeLocation?.ToString(),
            }));
            builder.ConfigureTestServices(services =>
            {
                services.RemoveAll<TimeProvider>();
                services.AddSingleton<TimeProvider>(Clock);
                services.RemoveAll<FleetOAuthClient>();
                services.RemoveAll<HttpClient>();
                services.AddSingleton(_ => new HttpClient(Exchange));
                services.AddSingleton(provider => new FleetOAuthClient(
                    provider.GetRequiredService<HttpClient>(), provider.GetRequiredService<FleetOptions>()));
            });
        }

        public HttpClient NewBrowser() => CreateClient(new WebApplicationFactoryClientOptions
        {
            BaseAddress = new Uri(Origin),
            HandleCookies = true,
            AllowAutoRedirect = false,
        });
    }

    private sealed class FakeClock : TimeProvider
    {
        private DateTimeOffset _now = new(2026, 1, 1, 0, 0, 0, TimeSpan.Zero);
        public override DateTimeOffset GetUtcNow() => _now;
        public void Advance(TimeSpan duration) => _now = _now.Add(duration);
    }

    private sealed class FakeExchange(HttpStatusCode responseStatus, string? grantedScopes, string accessToken,
        string? scopeJson) : HttpMessageHandler
    {
        public ConcurrentQueue<(string Uri, string? MediaType, string Body)> Requests { get; } = new();

        private string ResponseJson()
        {
            if (responseStatus != HttpStatusCode.OK) return """{"error_description":"fixture-private-upstream-error"}""";
            var body = new Dictionary<string, object>
            {
                ["access_token"] = accessToken,
                ["refresh_token"] = RefreshToken,
                ["expires_in"] = 3600,
            };
            if (scopeJson is not null)
            {
                using var json = JsonDocument.Parse(scopeJson);
                body["scope"] = json.RootElement.Clone();
            }
            else if (grantedScopes is not null)
            {
                body["scope"] = grantedScopes;
            }
            return JsonSerializer.Serialize(body);
        }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            // 所有上游請求只進這個測試 handler，不會連到任何外部服務。
            var body = await request.Content!.ReadAsStringAsync(cancellationToken);
            Requests.Enqueue((request.RequestUri!.AbsoluteUri, request.Content.Headers.ContentType?.MediaType, body));
            return new HttpResponseMessage(responseStatus)
            {
                Content = new StringContent(ResponseJson(), Encoding.UTF8, "application/json"),
            };
        }
    }
}
