# Autotouch D SDK

[![CI](https://github.com/Autotouch-AI/autotouch-d/actions/workflows/ci.yml/badge.svg)](https://github.com/Autotouch-AI/autotouch-d/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Official D client SDK for the [Autotouch AI](https://www.autotouch.ai) REST API.

Autotouch is the outbound harness that puts account research, buying signals, verified emails and mobile numbers, multichannel sequences, a parallel dialer (up to 6 lines at once), and a unified inbox in one workspace—so both AI agents and reps work from the full context, whether you automate outreach or keep rep approval in the loop.

- **Standard Phobos only** — built on `std.net.curl`, `std.json`, and `std.format` with no external DUB dependencies.
- **Full REST API coverage** — auth checks, leads CRUD, scalar-only updates, contact channels, company CRUD, search queries, and canonical bulk deletes.
- **Pluggable HTTP transport** — inject a custom `Transport` delegate for fast, deterministic offline unit tests.
- **Structured errors** — inspect HTTP status codes, raw response bodies, parsed JSON payloads, and extracted server messages via `AutotouchException`.

## Installation

Add `autotouch` to your `dub.json`:

```json
{
    "dependencies": {
        "autotouch": "~>0.1.0"
    }
}
```

Or with `dub.sdl`:

```sdl
dependency "autotouch" version="~>0.1.0"
```

## Authentication

Generate a scoped Developer API Key in [Autotouch](https://app.autotouch.ai) (**Settings -> Developer API Keys**). See the [Autotouch REST API documentation](https://www.autotouch.ai/docs/api) for required scopes (`leads:read`, `leads:write`, `companies:read`, `companies:write`).

Export `AUTOTOUCH_API_KEY` and call `AutotouchClient.fromEnv()`, or pass your key directly to `new AutotouchClient(apiKey)`:

```bash
export AUTOTOUCH_API_KEY="your-api-key"
```

```d
import std.stdio : writeln;
import autotouch;

void main() {
    auto client = AutotouchClient.fromEnv();
    auto auth = client.checkAuth();
    writeln(auth.toPrettyString());
}
```

## Quickstart

### Leads

```d
import std.json : parseJSON;
import std.typecons : nullable;
import autotouch;

void leadWorkflow(AutotouchClient client) {
    // Create a lead (POST /leads/)
    auto created = client.createLead(parseJSON(`{
        "email": "alex@acme.com",
        "first_name": "Alex",
        "last_name": "Rivera",
        "title": "VP of Sales",
        "company_name": "Acme Corp",
        "company_domain": "acme.com",
        "lead_status": "qualified"
    }`));
    auto leadId = created["id"].str;

    // Fetch a lead (GET /leads/{id})
    auto fetched = client.getLead(leadId);
    auto email = primaryEmail(fetched);

    // Update scalar profile fields only (PUT /leads/{id})
    client.updateLead(leadId, parseJSON(`{
        "title": "SVP of Sales",
        "lead_status": "active"
    }`));

    // Add additional emails or phones (POST /leads/{id}/contact-channels)
    client.addLeadContactChannels(
        leadId,
        ["alex.rivera@acme.com"],
        ["+14155550199"]
    );

    // Query leads (POST /leads/query)
    LeadQuery lq;
    lq.search = "Acme";
    lq.limit = 25;
    lq.includeCount = nullable(true);
    auto page = client.queryLeads(lq);

    // Delete leads by ID (POST /leads/delete)
    client.deleteLeads([leadId]);
}
```

### Companies

```d
import std.json : parseJSON;
import autotouch;

void companyWorkflow(AutotouchClient client) {
    // Create a company (POST /companies/) — employee_count is coerced to a string
    auto created = client.createCompany(parseJSON(`{
        "name": "Acme Corp",
        "domain": "acme.com",
        "industry": "B2B Software",
        "employee_count": "120"
    }`));
    auto companyId = created["id"].str;

    // Fetch a company (GET /companies/{id})
    auto fetched = client.getCompany(companyId);

    // Update mutable fields (PATCH /companies/{id}) — domain is omitted automatically
    client.updateCompany(companyId, parseJSON(`{
        "industry": "Enterprise Software",
        "employee_count": "150"
    }`));

    // Query companies (POST /companies/query)
    CompanyQuery cq;
    cq.search = "Acme";
    cq.qualifiedOnly = false;
    cq.limit = 25;
    auto results = client.queryCompanies(cq);

    // Delete companies by ID (POST /companies/delete)
    client.deleteCompanies([companyId]);
}
```

## Error Handling

```d
import std.stdio : writeln;
import autotouch;

void handleErrors(AutotouchClient client) {
    try {
        client.getLead("nonexistent-id");
    } catch (AutotouchException e) {
        if (e.isNotFound()) {
            writeln("Lead not found: ", e.msg);
        } else if (e.isAuthError()) {
            writeln("Check AUTOTOUCH_API_KEY: ", e.msg);
        } else {
            writeln("API error (HTTP ", e.statusCode, "): ", e.msg);
        }
    }
}
```

## Development

```bash
dub test
dub build
```

## Links

- Website: [https://www.autotouch.ai](https://www.autotouch.ai)
- API Documentation: [https://www.autotouch.ai/docs/api](https://www.autotouch.ai/docs/api)
- Source: [https://github.com/Autotouch-AI/autotouch-d](https://github.com/Autotouch-AI/autotouch-d)
- Support: `support@autotouch.ai`

## License

MIT — see [LICENSE](LICENSE).
