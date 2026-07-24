# ai/prompts/

Prompt templates with `{{placeholder}}` tokens, loaded via
`ai.prompts.render(name, **values)`. Kept out of the code so wording can change
without touching logic.

| File | Used by |
|---|---|
| `iac_generate.txt` | `iac_generator.build_brief()` — reference-grounded Terraform |
| `agent_decide.txt` | `agent.decide()` — pick one allowlisted action |
| `command_router.txt` | `command_router.route()` — map a PR comment to a preview command |
| `summarize.txt` | `summarize.summarize()` — AI summary of a PR diff (`/ops summarize`) |

Tokens use `{{name}}` (not `str.format`) because the prompts contain literal JSON.
