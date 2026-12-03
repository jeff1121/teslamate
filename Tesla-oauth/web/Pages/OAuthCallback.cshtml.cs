using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;
using TeslaOAuth.Web.Services;

namespace TeslaOAuth.Web.Pages;

[Authorize]
public sealed class OAuthCallbackModel(OAuthTransactions transactions, FleetOAuthClient client) : PageModel
{
    public async Task<IActionResult> OnGetAsync(CancellationToken cancellationToken)
    {
        var browserId = User.FindFirst(FleetOptions.SessionClaim)?.Value;
        var states = Request.Query["state"];
        if (browserId is null || states.Count != 1 || states[0] is not { } state
            || !transactions.ConsumeState(browserId, state))
        {
            return StatusCode(StatusCodes.Status400BadRequest, "回呼不屬於這次授權，或工作階段已失效。");
        }

        var codes = Request.Query["code"];
        if (Request.Query.ContainsKey("error") || codes.Count != 1
            || codes[0] is not { Length: > 0 and <= 4096 } code)
        {
            transactions.Cancel(browserId);
        }
        else
        {
            var tokens = await client.ExchangeAsync(code, cancellationToken);
            if (tokens is null || !transactions.Complete(browserId, tokens))
            {
                transactions.Cancel(browserId);
            }
        }

        // 回呼的查詢參數不能出現在結果頁網址中。
        Response.Headers.Location = "/result";
        return StatusCode(StatusCodes.Status303SeeOther);
    }
}
