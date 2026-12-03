using System.Security.Claims;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Authentication.Cookies;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;
using TeslaOAuth.Web.Services;

namespace TeslaOAuth.Web.Pages;

public sealed class IndexModel(FleetOptions settings, OAuthTransactions transactions, FleetOAuthClient client) : PageModel
{
    public string? ErrorMessage { get; private set; }

    public async Task<IActionResult> OnPostAsync([FromForm] string? operatorKey)
    {
        if (!settings.MatchesOperatorKey(operatorKey))
        {
            Response.StatusCode = StatusCodes.Status401Unauthorized;
            ErrorMessage = "操作者金鑰不符。";
            return Page();
        }

        if (User.FindFirst(FleetOptions.SessionClaim)?.Value is { } previous)
        {
            transactions.Cancel(previous);
        }
        if (transactions.Start() is not { } attempt)
        {
            Response.StatusCode = StatusCodes.Status429TooManyRequests;
            ErrorMessage = "授權工作階段已達上限，請稍後再試。";
            return Page();
        }

        var identity = new ClaimsIdentity(
            [new Claim(FleetOptions.SessionClaim, attempt.BrowserId)],
            CookieAuthenticationDefaults.AuthenticationScheme);
        await HttpContext.SignInAsync(
            CookieAuthenticationDefaults.AuthenticationScheme,
            new ClaimsPrincipal(identity),
            new AuthenticationProperties { IsPersistent = false, AllowRefresh = false });

        Response.Headers.Location = client.AuthorizeUrl(attempt.State);
        return StatusCode(StatusCodes.Status303SeeOther);
    }
}
