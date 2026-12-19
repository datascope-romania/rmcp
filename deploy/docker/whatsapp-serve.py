"""Container entry for the WhatsApp MCP server (streamable HTTP).

Same as the checkout's serve_http.py, plus an explicit Host allowlist. FastMCP's
DNS-rebinding protection rejects any Host it doesn't know with 421, and rmcp
reaches this container by its compose name (Host: whatsapp-N:8092). Rather
than turn the protection off, list the names this container answers to in
WHATSAPP_MCP_ALLOWED_HOSTS (comma-separated, e.g. "whatsapp-1:8092").
Kept here, not in the whatsapp-mcp checkout, so that checkout stays untouched.
"""

import os

from mcp.server.transport_security import TransportSecuritySettings

from main import mcp

if __name__ == "__main__":
    port = int(os.getenv("WHATSAPP_MCP_PORT", "8092"))
    extra = [h.strip() for h in os.getenv("WHATSAPP_MCP_ALLOWED_HOSTS", "").split(",") if h.strip()]
    mcp.settings.host = os.getenv("WHATSAPP_MCP_HOST", "0.0.0.0")
    mcp.settings.port = port
    # Stateless, as in serve_http.py: rmcp's healthcheck sends no mcp-session-id.
    mcp.settings.stateless_http = True
    mcp.settings.transport_security = TransportSecuritySettings(
        enable_dns_rebinding_protection=True,
        allowed_hosts=[f"localhost:{port}", f"127.0.0.1:{port}", *extra],
        allowed_origins=[],
    )
    mcp.run(transport="streamable-http")
