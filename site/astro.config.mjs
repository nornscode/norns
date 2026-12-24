import starlight from "@astrojs/starlight";
import { defineConfig } from "astro/config";
import starlightLinksValidator from "starlight-links-validator";
import starlightLlmsTxt from "starlight-llms-txt";

export default defineConfig({
  site: "https://docs.nornscode.com",
  integrations: [
    starlight({
      title: "Norns",
      description: "Documentation for Norns, an open-source runtime for persistent agents.",
      logo: { src: "./src/assets/logo.png", alt: "" },
      favicon: "/favicon.png",
      customCss: [
        "@fontsource/ibm-plex-sans/400.css",
        "@fontsource/ibm-plex-sans/500.css",
        "@fontsource/ibm-plex-sans/600.css",
        "@fontsource/ibm-plex-mono/400.css",
        "./src/styles/norns.css",
      ],
      social: [{ icon: "github", label: "GitHub", href: "https://github.com/nornscode/norns" }],
      editLink: { baseUrl: "https://github.com/nornscode/norns/edit/main/site/" },
      expressiveCode: { themes: ["github-dark-default", "github-light-default"], defaultProps: { frame: "none" }, styleOverrides: { borderRadius: "4px" } },
      plugins: [
        starlightLinksValidator({ errorOnLocalLinks: false }),
        starlightLlmsTxt({ description: "Norns is an open-source runtime for persistent agents." }),
      ],
      sidebar: [
        { label: "Start", items: ["index", "quickstart", "how-it-works"] },
        {
          label: "Concepts",
          items: ["concepts/agents", "concepts/runs", "concepts/conversations", "concepts/workers", "concepts/tools"],
        },
        {
          label: "Guides",
          items: [
            "guides/ask-a-person", "guides/schedules-and-events", "guides/subagents", "guides/goals",
            "guides/connections", "guides/webhooks", "guides/credentials", "guides/who-may-use-tools",
            "guides/spend", "guides/history", "guides/debugging", "guides/mcp",
          ],
        },
        { label: "SDKs", items: ["sdks/python", "sdks/typescript", "sdks/elixir"] },
        { label: "Running Norns", items: ["self-hosting", "cli"] },
        { label: "API reference", collapsed: true, items: [{ autogenerate: { directory: "api" } }] },
      ],
    }),
  ],
});
