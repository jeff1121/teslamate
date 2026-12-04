using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Authentication.Cookies;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc.RazorPages;
using TeslaOAuth.Web.Services;

namespace TeslaOAuth.Web.Pages;

[Authorize]
public sealed class ResultModel(OAuthTransactions transactions, FleetOptions settings) : PageModel
{
    public FleetTokens? Tokens { get; private set; }
    public string Region => settings.Region;
    public string Audience => settings.Audience;

    public async Task OnGetAsync()
    {
        if (User.FindFirst(FleetOptions.SessionClaim)?.Value is { } browserId)
        {
            Tokens = transactions.TakeResult(browserId);
            if (Tokens is null) transactions.Cancel(browserId);
        }

        if (Tokens is null) Response.StatusCode = StatusCodes.Status410Gone;
        await HttpContext.SignOutAsync(CookieAuthenticationDefaults.AuthenticationScheme);
    }
}
