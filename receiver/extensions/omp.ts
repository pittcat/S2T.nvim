// Rendered OMP extension entry. The installer replaces the placeholders with the
// local hub URL, this agent's install secret, diagnostic client version, and
// extension template version.
// Never place a control token or another agent's secret here.
import { createAgentReceiverExtension } from "./shared.ts";

export default createAgentReceiverExtension({
  agent: "omp",
  hubUrl: "__S2T_HUB_URL__",
  agentSecret: "__S2T_AGENT_SECRET__",
  clientVersion: "__S2T_CLIENT_VERSION__",
  extensionVersion: "__S2T_EXTENSION_VERSION__",
});
