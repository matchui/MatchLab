// What the app loads into its JavaScript runtime: the web APIs the
// engine lacks, then the agent harness that needs them. Order matters.
import "./web/base.ts";
import "./web/fetch.ts";
import "./agent.ts";
import { send } from "./host.ts";

send({ t: "ready" });
