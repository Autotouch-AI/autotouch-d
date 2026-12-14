/// Official D client SDK for the Autotouch AI REST API.
///
/// Built on the standard Phobos library (`std.net.curl`, `std.json`,
/// `std.format`) with a pluggable transport delegate for deterministic offline
/// unit tests.
module autotouch.client;

import core.time : dur;
import std.algorithm : canFind;
import std.array : appender, join;
import std.conv : to;
import std.format : format;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.net.curl : HTTP;
import std.process : environment;
import std.string : endsWith, startsWith, strip, stripRight, toUpper;
import std.typecons : Nullable, nullable;
import std.uri : encodeComponent;

/// Default Autotouch REST API base URL.
enum string DEFAULT_BASE_URL = "https://app.autotouch.ai/api";

/// Default HTTP request timeout in milliseconds.
enum int DEFAULT_TIMEOUT_MS = 30_000;

/// Current SDK version.
enum string SDK_VERSION = "0.1.0";

/// Default User-Agent header sent with API requests.
enum string DEFAULT_USER_AGENT = "autotouch-d/" ~ SDK_VERSION;

/// Environment variable storing the Autotouch Developer API key.
enum string ENV_API_KEY = "AUTOTOUCH_API_KEY";

/// Environment variable storing an optional base URL override.
enum string ENV_BASE_URL = "AUTOTOUCH_BASE_URL";

private immutable string[] LEAD_CONTACT_CHANNEL_KEYS = [
    "email",
    "email_addresses",
    "phone",
    "phone_number",
    "primary_phone",
    "phone_numbers",
];

/// Represents an outbound HTTP request passed to a [`Transport`] delegate.
struct AutotouchRequest {
    string method;
    string url;
    string[string] headers;
    string payload;
}

/// Represents an HTTP response returned by a [`Transport`] delegate.
struct AutotouchResponse {
    int statusCode;
    string responseBody;
    string[string] headers;
}

/// Pluggable HTTP transport delegate for production requests and offline tests.
alias Transport = AutotouchResponse delegate(AutotouchRequest req);

/// Raised when client configuration is missing or invalid.
class AutotouchConfigException : Exception {
    this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow {
        super(msg, file, line);
    }
}

/// Raised when the Autotouch REST API returns a non-2xx HTTP status code.
class AutotouchException : Exception {
    int statusCode;
    string rawBody;
    JSONValue responseBody;

    this(
        int statusCode,
        string msg,
        string rawBody = "",
        JSONValue responseBody = JSONValue(null),
        string file = __FILE__,
        size_t line = __LINE__
    ) {
        super(msg, file, line);
        this.statusCode = statusCode;
        this.rawBody = rawBody;
        this.responseBody = responseBody;
    }

    bool isAuthError() const @safe pure nothrow {
        return statusCode == 401;
    }

    bool isForbidden() const @safe pure nothrow {
        return statusCode == 403;
    }

    bool isNotFound() const @safe pure nothrow {
        return statusCode == 404;
    }

    bool isValidationError() const @safe pure nothrow {
        return statusCode == 400 || statusCode == 422;
    }

    bool isRateLimited() const @safe pure nothrow {
        return statusCode == 429;
    }

    bool isServerError() const @safe pure nothrow {
        return statusCode >= 500 && statusCode < 600;
    }
}

/// Search, filter, and pagination options for `POST /leads/query`.
struct LeadQuery {
    string search;
    Nullable!JSONValue filter;
    Nullable!JSONValue sort;
    int limit = 25;
    string cursor;
    Nullable!bool includeCount;
    Nullable!bool includeResearchData;
    string[] visibleColumns;
}

/// Search, filter, and pagination options for `POST /companies/query`.
struct CompanyQuery {
    string search;
    bool qualifiedOnly = false;
    Nullable!JSONValue filter;
    string sort;
    string order;
    int limit = 25;
    Nullable!int offset;
    string cursor;
    Nullable!bool includeMemory;
    string[] columns;
}

/// Returns the default `std.net.curl` HTTPS transport.
Transport defaultTransport(int timeoutMs = DEFAULT_TIMEOUT_MS) {
    return (AutotouchRequest req) {
        auto http = HTTP(req.url);
        http.operationTimeout = dur!"msecs"(timeoutMs);

        auto responseBuf = appender!string();
        http.onReceive = (ubyte[] data) {
            responseBuf.put(cast(const(char)[]) data);
            return data.length;
        };

        int statusCode = 0;
        http.onReceiveStatusLine = (HTTP.StatusLine status) {
            statusCode = status.code;
        };

        string[string] respHeaders;
        http.onReceiveHeader = (in char[] key, in char[] value) {
            respHeaders[key.idup] = value.idup;
        };

        const bool usesSetPostData = (req.method == "POST" || req.method == "PATCH");

        foreach (k, v; req.headers) {
            if (usesSetPostData && k == "Content-Type") {
                continue;
            }
            http.addRequestHeader(k, v);
        }

        if (req.method == "PUT") {
            const(ubyte)[] remaining = cast(const(ubyte)[]) req.payload;
            http.method = HTTP.Method.put;
            http.contentLength = remaining.length;
            http.onSend = (void[] buf) {
                const size_t n = remaining.length < buf.length ? remaining.length : buf.length;
                if (n > 0) {
                    (cast(ubyte[]) buf)[0 .. n] = remaining[0 .. n];
                    remaining = remaining[n .. $];
                }
                return n;
            };
        } else if (req.method == "PATCH") {
            http.setPostData(req.payload, "application/json");
            http.method = HTTP.Method.patch;
        } else if (req.method == "POST") {
            http.setPostData(req.payload, "application/json");
            http.method = HTTP.Method.post;
        } else if (req.method == "DELETE") {
            http.method = HTTP.Method.del;
        } else {
            http.method = HTTP.Method.get;
        }

        http.perform();

        return AutotouchResponse(statusCode, responseBuf.data, respHeaders);
    };
}

/// Client for the Autotouch AI REST API.
class AutotouchClient {
    private string _apiKey;
    private string _baseUrl;
    private int _timeoutMs;
    private string _userAgent;
    private Transport _transport;

    /// Constructs a new client authenticated with `apiKey`.
    this(
        string apiKey,
        string baseUrl = DEFAULT_BASE_URL,
        int timeoutMs = DEFAULT_TIMEOUT_MS,
        string userAgent = DEFAULT_USER_AGENT,
        Transport transport = null
    ) {
        const cleanKey = apiKey.strip();
        if (cleanKey.length == 0) {
            throw new AutotouchConfigException(
                format("autotouch: missing API key; pass apiKey or set %s", ENV_API_KEY)
            );
        }

        const cleanBase = baseUrl.strip().stripRight("/");
        if (cleanBase.length == 0) {
            throw new AutotouchConfigException("autotouch: baseUrl must not be empty");
        }

        if (timeoutMs <= 0) {
            throw new AutotouchConfigException("autotouch: timeoutMs must be positive");
        }

        const cleanAgent = userAgent.strip();
        if (cleanAgent.length == 0) {
            throw new AutotouchConfigException("autotouch: userAgent must not be empty");
        }

        this._apiKey = cleanKey;
        this._baseUrl = cleanBase;
        this._timeoutMs = timeoutMs;
        this._userAgent = cleanAgent;
        this._transport = transport !is null ? transport : defaultTransport(timeoutMs);
    }

    /// Constructs a client from `AUTOTOUCH_API_KEY` (and optional `AUTOTOUCH_BASE_URL`).
    static AutotouchClient fromEnv(
        string baseUrl = "",
        int timeoutMs = DEFAULT_TIMEOUT_MS,
        string userAgent = DEFAULT_USER_AGENT,
        Transport transport = null
    ) {
        const apiKey = environment.get(ENV_API_KEY, "");
        string resolvedBase = baseUrl.strip();
        if (resolvedBase.length == 0) {
            const envBase = environment.get(ENV_BASE_URL, "").strip();
            resolvedBase = envBase.length > 0 ? envBase : DEFAULT_BASE_URL;
        }
        return new AutotouchClient(apiKey, resolvedBase, timeoutMs, userAgent, transport);
    }

    /// Configured API base URL.
    @property string baseUrl() const @safe pure nothrow {
        return _baseUrl;
    }

    /// Configured request timeout in milliseconds.
    @property int timeoutMs() const @safe pure nothrow {
        return _timeoutMs;
    }

    /// Configured User-Agent header value.
    @property string userAgent() const @safe pure nothrow {
        return _userAgent;
    }

    /// Formats client metadata without exposing the API key.
    override string toString() const {
        return format(`AutotouchClient(baseUrl="%s")`, _baseUrl);
    }

    /// Sends an authenticated JSON request to `path` relative to `baseUrl`.
    JSONValue request(string method, string path, Nullable!JSONValue payload = Nullable!JSONValue.init) {
        const normalizedPath = path.startsWith("/") ? path : "/" ~ path;
        const fullUrl = _baseUrl ~ normalizedPath;
        const payloadStr = payload.isNull ? "" : payload.get().toString();

        string[string] headers;
        headers["Authorization"] = "Bearer " ~ _apiKey;
        headers["Accept"] = "application/json";
        headers["Content-Type"] = "application/json";
        headers["User-Agent"] = _userAgent;

        auto req = AutotouchRequest(
            method.toUpper(),
            fullUrl,
            headers,
            payloadStr
        );

        auto resp = _transport(req);
        auto parsed = tryParseJson(resp.responseBody);

        if (resp.statusCode < 200 || resp.statusCode >= 300) {
            const errMsg = extractErrorMessage(resp.statusCode, parsed, resp.responseBody);
            throw new AutotouchException(
                resp.statusCode,
                format("autotouch: HTTP %d: %s", resp.statusCode, errMsg),
                resp.responseBody,
                parsed.isNull ? JSONValue(null) : parsed.get()
            );
        }

        if (parsed.isNull) {
            return emptyJsonObject();
        }
        return parsed.get();
    }

    // -----------------------------------------------------------------------
    // Auth
    // -----------------------------------------------------------------------

    /// Verifies the configured API key via `GET /auth/check`.
    JSONValue checkAuth() {
        return request("GET", "/auth/check");
    }

    // -----------------------------------------------------------------------
    // Leads
    // -----------------------------------------------------------------------

    /// Creates a lead via `POST /leads/`.
    JSONValue createLead(JSONValue payload) {
        requireJsonObject(payload, "lead payload");
        return request("POST", "/leads/", nullable(payload));
    }

    /// Fetches a single lead by ID via `GET /leads/{id}`.
    JSONValue getLead(string leadId) {
        const id = requireNonEmpty(leadId, "leadId");
        return request("GET", "/leads/" ~ encodeComponent(id));
    }

    /// Updates scalar profile fields on an existing lead via `PUT /leads/{id}`.
    ///
    /// Contact channel fields (`email`, `email_addresses`, `phone`, `phone_number`,
    /// `primary_phone`, `phone_numbers`) and nested objects/arrays are omitted;
    /// use [`addLeadContactChannels`] to attach emails or phone numbers.
    JSONValue updateLead(string leadId, JSONValue payload) {
        const id = requireNonEmpty(leadId, "leadId");
        requireJsonObject(payload, "lead update payload");

        JSONValue[string] filtered;
        foreach (string k, JSONValue v; payload.object) {
            if (LEAD_CONTACT_CHANNEL_KEYS.canFind(k)) {
                continue;
            }
            if (v.type == JSONType.object || v.type == JSONType.array) {
                continue;
            }
            filtered[k] = v;
        }

        return request("PUT", "/leads/" ~ encodeComponent(id), nullable(JSONValue(filtered)));
    }

    /// Merges additional emails and/or phone numbers onto an existing lead via
    /// `POST /leads/{id}/contact-channels`.
    JSONValue addLeadContactChannels(string leadId, string[] emails = null, string[] phones = null) {
        const id = requireNonEmpty(leadId, "leadId");
        auto cleanEmails = cleanStrings(emails);
        auto cleanPhones = cleanStrings(phones);

        if (cleanEmails.length == 0 && cleanPhones.length == 0) {
            throw new Exception("autotouch: provide at least one non-empty email or phone contact channel");
        }

        JSONValue[string] bodyObj;
        if (cleanEmails.length > 0) {
            bodyObj["emails"] = JSONValue(cleanEmails);
        }
        if (cleanPhones.length > 0) {
            bodyObj["phones"] = JSONValue(cleanPhones);
        }

        return request(
            "POST",
            "/leads/" ~ encodeComponent(id) ~ "/contact-channels",
            nullable(JSONValue(bodyObj))
        );
    }

    /// Searches, filters, and paginates leads via `POST /leads/query`.
    JSONValue queryLeads(LeadQuery query = LeadQuery.init) {
        if (query.limit < 1) {
            throw new Exception("autotouch: limit must be at least 1");
        }

        JSONValue[string] pagination;
        pagination["limit"] = JSONValue(query.limit);
        const cleanCursor = query.cursor.strip();
        if (cleanCursor.length > 0) {
            pagination["cursor"] = JSONValue(cleanCursor);
        }

        JSONValue[string] bodyObj;
        bodyObj["pagination"] = JSONValue(pagination);

        const cleanSearch = query.search.strip();
        if (cleanSearch.length > 0) {
            bodyObj["search"] = JSONValue(cleanSearch);
        }
        if (!query.filter.isNull) {
            bodyObj["filter"] = query.filter.get();
        }
        if (!query.sort.isNull) {
            bodyObj["sort"] = query.sort.get();
        }
        if (!query.includeCount.isNull) {
            bodyObj["include_count"] = JSONValue(query.includeCount.get());
        }
        if (!query.includeResearchData.isNull) {
            bodyObj["include_research_data"] = JSONValue(query.includeResearchData.get());
        }
        auto cleanCols = cleanStrings(query.visibleColumns);
        if (cleanCols.length > 0) {
            bodyObj["visible_columns"] = JSONValue(cleanCols);
        }

        return request("POST", "/leads/query", nullable(JSONValue(bodyObj)));
    }

    /// Deletes one or more leads by ID via `POST /leads/delete` using the
    /// canonical `{"selection":{"mode":"ids","ids":[...]}}` payload.
    JSONValue deleteLeads(string[] leadIds) {
        auto ids = normalizeIds(leadIds, "leadIds");
        return request("POST", "/leads/delete", nullable(buildDeleteSelection(ids)));
    }

    // -----------------------------------------------------------------------
    // Companies
    // -----------------------------------------------------------------------

    /// Creates a company via `POST /companies/`.
    ///
    /// Coerces `employee_count` to a JSON string as required by the Autotouch REST API.
    JSONValue createCompany(JSONValue payload) {
        requireJsonObject(payload, "company payload");
        auto normalized = coerceEmployeeCount(payload);
        return request("POST", "/companies/", nullable(normalized));
    }

    /// Fetches a single company by ID via `GET /companies/{id}`.
    JSONValue getCompany(string companyId) {
        const id = requireNonEmpty(companyId, "companyId");
        return request("GET", "/companies/" ~ encodeComponent(id));
    }

    /// Updates mutable company fields via `PATCH /companies/{id}`.
    ///
    /// Omits `domain` (immutable on update) and coerces `employee_count` to a string.
    JSONValue updateCompany(string companyId, JSONValue payload) {
        const id = requireNonEmpty(companyId, "companyId");
        requireJsonObject(payload, "company update payload");

        auto coerced = coerceEmployeeCount(payload);
        JSONValue[string] filtered;
        foreach (string k, JSONValue v; coerced.object) {
            if (k == "domain") {
                continue;
            }
            filtered[k] = v;
        }

        return request("PATCH", "/companies/" ~ encodeComponent(id), nullable(JSONValue(filtered)));
    }

    /// Searches, filters, and paginates companies via `POST /companies/query`.
    JSONValue queryCompanies(CompanyQuery query = CompanyQuery.init) {
        if (query.limit < 1) {
            throw new Exception("autotouch: limit must be at least 1");
        }

        JSONValue[string] bodyObj;
        bodyObj["qualified_only"] = JSONValue(query.qualifiedOnly);
        bodyObj["limit"] = JSONValue(query.limit);

        const cleanSearch = query.search.strip();
        if (cleanSearch.length > 0) {
            bodyObj["search"] = JSONValue(cleanSearch);
        }
        if (!query.filter.isNull) {
            bodyObj["filter"] = query.filter.get();
        }
        const cleanSort = query.sort.strip();
        if (cleanSort.length > 0) {
            bodyObj["sort"] = JSONValue(cleanSort);
        }
        const cleanOrder = query.order.strip();
        if (cleanOrder.length > 0) {
            bodyObj["order"] = JSONValue(cleanOrder);
        }
        if (!query.offset.isNull) {
            bodyObj["offset"] = JSONValue(query.offset.get());
        }
        const cleanCursor = query.cursor.strip();
        if (cleanCursor.length > 0) {
            bodyObj["cursor"] = JSONValue(cleanCursor);
        }
        if (!query.includeMemory.isNull) {
            bodyObj["include_memory"] = JSONValue(query.includeMemory.get());
        }
        auto cleanCols = cleanStrings(query.columns);
        if (cleanCols.length > 0) {
            bodyObj["columns"] = JSONValue(cleanCols);
        }

        return request("POST", "/companies/query", nullable(JSONValue(bodyObj)));
    }

    /// Deletes one or more companies by ID via `POST /companies/delete` using the
    /// canonical `{"selection":{"mode":"ids","ids":[...]}}` payload.
    JSONValue deleteCompanies(string[] companyIds) {
        auto ids = normalizeIds(companyIds, "companyIds");
        return request("POST", "/companies/delete", nullable(buildDeleteSelection(ids)));
    }
}

/// Extracts the primary email from a lead JSON object (`email` or `email_addresses`).
string primaryEmail(JSONValue lead) {
    if (lead.type != JSONType.object) {
        return "";
    }
    if (auto pEmail = "email" in lead.object) {
        if (pEmail.type == JSONType.string) {
            const direct = pEmail.str.strip();
            if (direct.length > 0) {
                return direct;
            }
        }
    }
    if (auto pAddrs = "email_addresses" in lead.object) {
        if (pAddrs.type == JSONType.array) {
            string first;
            foreach (entry; pAddrs.array) {
                string addr;
                bool isPrimary = false;
                if (entry.type == JSONType.string) {
                    addr = entry.str.strip();
                } else if (entry.type == JSONType.object) {
                    if (auto pAddr = "address" in entry.object) {
                        if (pAddr.type == JSONType.string) {
                            addr = pAddr.str.strip();
                        }
                    } else if (auto pAlt = "email" in entry.object) {
                        if (pAlt.type == JSONType.string) {
                            addr = pAlt.str.strip();
                        }
                    }
                    if (auto pPrim = "is_primary" in entry.object) {
                        isPrimary = (pPrim.type == JSONType.true_);
                    } else if (auto pPrim2 = "primary" in entry.object) {
                        isPrimary = (pPrim2.type == JSONType.true_);
                    }
                }
                if (addr.length > 0) {
                    if (isPrimary) {
                        return addr;
                    }
                    if (first.length == 0) {
                        first = addr;
                    }
                }
            }
            return first;
        }
    }
    return "";
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

private JSONValue emptyJsonObject() {
    JSONValue[string] empty;
    return JSONValue(empty);
}

private void requireJsonObject(JSONValue val, string field) {
    if (val.type != JSONType.object) {
        throw new Exception(format("autotouch: %s must be a JSON object", field));
    }
}

private string requireNonEmpty(string value, string field) {
    const clean = value.strip();
    if (clean.length == 0) {
        throw new Exception(format("autotouch: %s must be a non-empty string", field));
    }
    return clean;
}

private string[] cleanStrings(const(string)[] items) {
    string[] cleaned;
    foreach (item; items) {
        const s = item.strip();
        if (s.length > 0) {
            cleaned ~= s;
        }
    }
    return cleaned;
}

private string[] normalizeIds(const(string)[] ids, string field) {
    auto cleaned = cleanStrings(ids);
    if (cleaned.length == 0) {
        throw new Exception(format("autotouch: %s must contain at least one non-empty ID", field));
    }
    return cleaned;
}

private JSONValue buildDeleteSelection(string[] ids) {
    JSONValue[string] selection;
    selection["mode"] = JSONValue("ids");
    selection["ids"] = JSONValue(ids);

    JSONValue[string] root;
    root["selection"] = JSONValue(selection);
    return JSONValue(root);
}

private JSONValue coerceEmployeeCount(JSONValue payload) {
    JSONValue[string] copy;
    foreach (string k, JSONValue v; payload.object) {
        if (k == "employee_count") {
            final switch (v.type) {
                case JSONType.string:
                case JSONType.null_:
                    copy[k] = v;
                    break;
                case JSONType.integer:
                    copy[k] = JSONValue(to!string(v.integer));
                    break;
                case JSONType.uinteger:
                    copy[k] = JSONValue(to!string(v.uinteger));
                    break;
                case JSONType.float_:
                    copy[k] = JSONValue(to!string(v.floating));
                    break;
                case JSONType.true_:
                    copy[k] = JSONValue("true");
                    break;
                case JSONType.false_:
                    copy[k] = JSONValue("false");
                    break;
                case JSONType.object:
                case JSONType.array:
                    copy[k] = JSONValue(v.toString());
                    break;
            }
        } else {
            copy[k] = v;
        }
    }
    return JSONValue(copy);
}

private Nullable!JSONValue tryParseJson(string raw) {
    const trimmed = raw.strip();
    if (trimmed.length == 0) {
        return Nullable!JSONValue.init;
    }
    try {
        return nullable(parseJSON(trimmed));
    } catch (JSONException) {
        return Nullable!JSONValue.init;
    }
}

private string extractDetailMessage(JSONValue detail) {
    if (detail.type == JSONType.string) {
        return detail.str.strip();
    }
    if (detail.type == JSONType.array) {
        string[] parts;
        foreach (item; detail.array) {
            if (item.type == JSONType.object) {
                if (auto pMsg = "msg" in item.object) {
                    if (pMsg.type == JSONType.string) {
                        const msg = pMsg.str.strip();
                        if (msg.length > 0) {
                            parts ~= msg;
                        }
                    }
                }
            }
        }
        return parts.join("; ");
    }
    if (detail.type == JSONType.object) {
        foreach (key; ["message", "error", "detail"]) {
            if (auto pVal = key in detail.object) {
                if (pVal.type == JSONType.string) {
                    const msg = pVal.str.strip();
                    if (msg.length > 0) {
                        return msg;
                    }
                }
            }
        }
    }
    return "";
}

private string extractErrorMessage(int statusCode, Nullable!JSONValue parsed, string rawBody) {
    if (!parsed.isNull && parsed.get().type == JSONType.object) {
        auto obj = parsed.get().object;
        if (auto pDetail = "detail" in obj) {
            const detailMsg = extractDetailMessage(*pDetail);
            if (detailMsg.length > 0) {
                return detailMsg;
            }
        }
        foreach (key; ["message", "error"]) {
            if (auto pVal = key in obj) {
                if (pVal.type == JSONType.string) {
                    const msg = pVal.str.strip();
                    if (msg.length > 0) {
                        return msg;
                    }
                }
            }
        }
    }
    const trimmed = rawBody.strip();
    if (trimmed.length > 0) {
        return trimmed;
    }
    return format("request failed with status %d", statusCode);
}

// ---------------------------------------------------------------------------
// Deterministic offline unit tests covering all 12 verified REST endpoints
// ---------------------------------------------------------------------------

unittest {
    // Config validation and safe string representation
    import std.exception : assertThrown;

    assertThrown!AutotouchConfigException(new AutotouchClient("   "));
    assertThrown!AutotouchConfigException(new AutotouchClient("key", "   "));
    assertThrown!AutotouchConfigException(new AutotouchClient("key", DEFAULT_BASE_URL, 0));

    auto client = new AutotouchClient(
        "secret-api-key",
        "https://app.autotouch.ai/api///",
        DEFAULT_TIMEOUT_MS,
        DEFAULT_USER_AGENT,
        (AutotouchRequest req) => AutotouchResponse(200, `{}`)
    );
    assert(client.baseUrl == "https://app.autotouch.ai/api");
    assert(!canFind(client.toString(), "secret-api-key"));
}

unittest {
    // 1. GET /auth/check
    AutotouchRequest captured;
    auto client = new AutotouchClient(
        "test-key",
        DEFAULT_BASE_URL,
        DEFAULT_TIMEOUT_MS,
        DEFAULT_USER_AGENT,
        (AutotouchRequest req) {
            captured = req;
            return AutotouchResponse(200, `{"authenticated":true,"user_id":"usr_1"}`);
        }
    );

    auto res = client.checkAuth();
    assert(captured.method == "GET");
    assert(captured.url == "https://app.autotouch.ai/api/auth/check");
    assert(captured.headers["Authorization"] == "Bearer test-key");
    assert(res["authenticated"].type == JSONType.true_);
    assert(res["user_id"].str == "usr_1");
}

unittest {
    // 2-7. All Lead endpoints: create, get, update (scalar-only), contact-channels, query, delete
    AutotouchRequest[] requests;
    auto client = new AutotouchClient(
        "test-key",
        DEFAULT_BASE_URL,
        DEFAULT_TIMEOUT_MS,
        DEFAULT_USER_AGENT,
        (AutotouchRequest req) {
            requests ~= req;
            if (req.url.endsWith("/leads/")) {
                return AutotouchResponse(201, `{"id":"lead_123","email":"alex@acme.com"}`);
            }
            if (req.url.endsWith("/leads/lead_123") && req.method == "GET") {
                return AutotouchResponse(
                    200,
                    `{"id":"lead_123","email_addresses":[{"address":"secondary@acme.com","is_primary":false},{"address":"alex@acme.com","is_primary":true}]}`
                );
            }
            return AutotouchResponse(200, `{"ok":true}`);
        }
    );

    // 2. POST /leads/
    auto created = client.createLead(parseJSON(`{"email":"alex@acme.com","first_name":"Alex","title":"VP of Sales"}`));
    assert(requests[$ - 1].method == "POST");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/leads/");
    assert(created["id"].str == "lead_123");

    // 3. GET /leads/{id}
    auto fetched = client.getLead("lead_123");
    assert(requests[$ - 1].method == "GET");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/leads/lead_123");
    assert(primaryEmail(fetched) == "alex@acme.com");

    // 4. PUT /leads/{id} (scalar fields only — contact channels and nested values omitted)
    client.updateLead(
        "lead_123",
        parseJSON(`{"title":"SVP of Sales","lead_status":"active","email":"blocked@acme.com","phone":"+14155550100","nested":{"a":1},"tags":["vip"]}`)
    );
    assert(requests[$ - 1].method == "PUT");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/leads/lead_123");
    auto putBody = parseJSON(requests[$ - 1].payload);
    assert(putBody["title"].str == "SVP of Sales");
    assert(putBody["lead_status"].str == "active");
    assert(("email" in putBody.object) is null);
    assert(("phone" in putBody.object) is null);
    assert(("nested" in putBody.object) is null);
    assert(("tags" in putBody.object) is null);

    // 5. POST /leads/{id}/contact-channels
    client.addLeadContactChannels("lead_123", ["alex.rivera@acme.com", " "], ["+14155550199"]);
    assert(requests[$ - 1].method == "POST");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/leads/lead_123/contact-channels");
    auto chBody = parseJSON(requests[$ - 1].payload);
    assert(chBody["emails"].array.length == 1);
    assert(chBody["emails"].array[0].str == "alex.rivera@acme.com");
    assert(chBody["phones"].array[0].str == "+14155550199");

    // 6. POST /leads/query
    LeadQuery lq;
    lq.search = "Acme";
    lq.limit = 50;
    lq.cursor = "cur_2";
    lq.includeCount = nullable(true);
    client.queryLeads(lq);
    assert(requests[$ - 1].method == "POST");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/leads/query");
    auto lqBody = parseJSON(requests[$ - 1].payload);
    assert(lqBody["search"].str == "Acme");
    assert(lqBody["pagination"]["limit"].integer == 50);
    assert(lqBody["pagination"]["cursor"].str == "cur_2");
    assert(lqBody["include_count"].type == JSONType.true_);

    // 7. POST /leads/delete
    client.deleteLeads(["lead_123", " lead_456 ", ""]);
    assert(requests[$ - 1].method == "POST");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/leads/delete");
    auto delBody = parseJSON(requests[$ - 1].payload);
    assert(delBody["selection"]["mode"].str == "ids");
    assert(delBody["selection"]["ids"].array.length == 2);
    assert(delBody["selection"]["ids"].array[0].str == "lead_123");
    assert(delBody["selection"]["ids"].array[1].str == "lead_456");
}

unittest {
    // 8-12. All Company endpoints: create (employee_count string), get, update (omit domain), query, delete
    AutotouchRequest[] requests;
    auto client = new AutotouchClient(
        "test-key",
        DEFAULT_BASE_URL,
        DEFAULT_TIMEOUT_MS,
        DEFAULT_USER_AGENT,
        (AutotouchRequest req) {
            requests ~= req;
            return AutotouchResponse(200, `{"id":"co_42","name":"Acme Corp"}`);
        }
    );

    // 8. POST /companies/ (coerces integer employee_count to string)
    client.createCompany(parseJSON(`{"name":"Acme Corp","domain":"acme.com","employee_count":150}`));
    assert(requests[$ - 1].method == "POST");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/companies/");
    auto createBody = parseJSON(requests[$ - 1].payload);
    assert(createBody["employee_count"].type == JSONType.string);
    assert(createBody["employee_count"].str == "150");

    // 9. GET /companies/{id}
    client.getCompany("co_42");
    assert(requests[$ - 1].method == "GET");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/companies/co_42");

    // 10. PATCH /companies/{id} (omits domain, coerces employee_count to string)
    client.updateCompany("co_42", parseJSON(`{"domain":"blocked.com","industry":"Enterprise SaaS","employee_count":200}`));
    assert(requests[$ - 1].method == "PATCH");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/companies/co_42");
    auto patchBody = parseJSON(requests[$ - 1].payload);
    assert(("domain" in patchBody.object) is null);
    assert(patchBody["industry"].str == "Enterprise SaaS");
    assert(patchBody["employee_count"].type == JSONType.string);
    assert(patchBody["employee_count"].str == "200");

    // 11. POST /companies/query
    CompanyQuery cq;
    cq.search = "Acme";
    cq.qualifiedOnly = true;
    cq.limit = 10;
    client.queryCompanies(cq);
    assert(requests[$ - 1].method == "POST");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/companies/query");
    auto cqBody = parseJSON(requests[$ - 1].payload);
    assert(cqBody["search"].str == "Acme");
    assert(cqBody["qualified_only"].type == JSONType.true_);
    assert(cqBody["limit"].integer == 10);

    // 12. POST /companies/delete
    client.deleteCompanies(["co_42"]);
    assert(requests[$ - 1].method == "POST");
    assert(requests[$ - 1].url == "https://app.autotouch.ai/api/companies/delete");
    auto delBody = parseJSON(requests[$ - 1].payload);
    assert(delBody["selection"]["mode"].str == "ids");
    assert(delBody["selection"]["ids"].array[0].str == "co_42");
}

unittest {
    // Structured API error extraction
    auto client = new AutotouchClient(
        "test-key",
        DEFAULT_BASE_URL,
        DEFAULT_TIMEOUT_MS,
        DEFAULT_USER_AGENT,
        (AutotouchRequest req) => AutotouchResponse(404, `{"detail":"Lead not found"}`)
    );

    bool caught = false;
    try {
        client.getLead("missing_id");
    } catch (AutotouchException e) {
        caught = true;
        assert(e.isNotFound());
        assert(!e.isAuthError());
        assert(e.statusCode == 404);
        assert(canFind(e.msg, "Lead not found"));
    }
    assert(caught);
}
