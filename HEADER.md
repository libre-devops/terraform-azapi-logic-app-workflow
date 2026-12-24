<!--
  Keep the title and badges OUTSIDE the centered <div>: the Terraform Registry's markdown renderer
  does not parse markdown inside an HTML block, so a # heading or [![badge]] in the div renders as
  literal text on the registry. Only the logo (HTML) goes in the div.
-->
<div align="center">
  <a href="https://libredevops.org">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://libredevops.org/assets/libre-devops-white.png">
      <img alt="Libre DevOps" src="https://libredevops.org/assets/libre-devops-black.png" width="300">
    </picture>
  </a>
</div>

# Terraform Azure Logic App Workflow (azapi)

Consumption Logic App workflows deployed whole through azapi: one PUT carries the definition (the
portal code-view export, rendered by `templatefile`), the typed parameter values, the generated
`$connections` parameter and the identity, so the template you author is what deploys.

[![CI](https://github.com/libre-devops/terraform-azapi-logic-app-workflow/actions/workflows/ci.yml/badge.svg)](https://github.com/libre-devops/terraform-azapi-logic-app-workflow/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/libre-devops/terraform-azapi-logic-app-workflow?sort=semver&label=release)](https://github.com/libre-devops/terraform-azapi-logic-app-workflow/releases/latest)
[![Terraform Registry](https://img.shields.io/badge/registry-libre--devops-7B42BC?logo=terraform&logoColor=white)](https://registry.terraform.io/namespaces/libre-devops)
[![License](https://img.shields.io/github/license/libre-devops/terraform-azapi-logic-app-workflow)](./LICENSE)

---

## Overview

This module is the **full-definition** way to run Consumption Logic Apps as code, built for the
portal-first workflow: develop in the designer, export the code view into a `.json.tftpl`
template, ctrl+F the values Terraform owns into `${tokens}`, and deploy the whole thing with
`templatefile(...)`. It sits beside
[`terraform-azurerm-logic-app-workflow`](https://github.com/libre-devops/terraform-azurerm-logic-app-workflow)
(the shell + per-resource authoring path, per the
[Libre DevOps Logic App standard](https://libredevops.org)) and deploys each workflow as one
resource instead:

- **One execution graph.** `runAfter` is the only ordering; there is no second `depends_on` graph
  across `azurerm_logic_app_trigger_*` / `azurerm_logic_app_action_*` resources to keep in
  lockstep, and no four-resources-per-playbook scatter.
- **The artefact is the portal export.** The definition deploys verbatim (decoded, never
  reshaped), so a portal export diffs cleanly against the rendered template. All three shapes
  Azure gives you paste straight in (see [Authoring](#authoring-paste-it-straight-out-of-azure)).
- **Whole-workflow lifecycle.** Create, update and destroy PUT/DELETE the workflow itself. A
  concurrency-singleton trigger never hits `CannotDisableTriggerConcurrency`, which only happens
  when a trigger is patched out of a live definition on its own.
- **Consumption connections.** Consumption accepts only V1 `Microsoft.Web/connections` (which
  also reject access policies); managed identity auth is the connection's
  `parameterValueType = "Alternative"` plus the `connectionProperties.authentication` block inside
  `$connections`, which the module generates from a typed map. Parameter declarations (including
  `$connections`) stay in the definition, exactly where the portal exports them; the module
  supplies only the values and validates the
  two halves against each other at plan time (undeclared values, missing `$connections`
  declarations and unknown callback triggers all fail the plan, not the run).
- **Sibling dispatch is ordered.** ARM validates a native `Workflow` dispatch action's target at
  PUT time (`NestedWorkflowNotFound`), and sibling references must be constructed ARM ids (a
  module-output reference from a definition would be a dependency cycle). Mark a workflow that
  dispatches to a sibling with `deploy_tier = 1`, and one whose target is itself a dispatcher (a
  router invoking a hooked handler) with `deploy_tier = 2`;
  each tier deploys after the ones below it, in the same module call.
- **SAS can be turned off.** `trigger.sas_authentication_enabled = false` emits
  `sasAuthenticationPolicy: Disabled`: the callback URL stops authenticating and the AAD policies
  become the only HTTP door (native Workflow dispatch and connector triggers never used SAS). The
  property is accepted by the resource provider on 2019-05-01, though absent from that version's
  published OpenAPI spec; a `check` flags SAS-off
  with no policy, since that trigger accepts no HTTP caller at all.
- **Plans stay quiet.** The default `response_export_values` is a trimmed stable set: `["*"]`
  echoes the whole GET response including volatile fields (`changedTime` and friends), which
  makes every plan a no-op update-in-place on every workflow. Widen it per
  workflow when you need more of the response.
- **Secrets stay out of state.** `SecureString` / `SecureObject` parameter values ride the
  provider's write-only `sensitive_body`, so they never appear in the plan output or the state's
  body. Rotation is detected by the provider's private-state hash; `sensitive_body_version` is
  deliberately not exposed, because its omit-unchanged-paths semantics would strip secure values
  from a full-resource PUT on unrelated updates. Only the `parameters` input does this. The
  definition is stored as it is written, so leave `defaultValue` and `allowedValues` empty on a
  secure parameter.

Anything the platform refuses is a plan-time `validation`: a valueless parameter, a policy with no
`aud` claim, connections with no `$connections` declaration, a callback trigger that does not exist.
`checks` only warn, about things that deploy and then fail later: an empty call, a definition with
no trigger, a connection the definition never references, a `$connections` declaration with nothing
wired to it, and a trigger with SAS off and no policy. One more warns about a secret that does not
come through `parameters` as `SecureString` or `SecureObject`: it is stored in the state in plain
text, or left out and not deployed. The same check warns when the definition declares such a parameter
with a plain type, because Azure then shows its value to everybody who can read the workflow.

## Authoring: paste it straight out of Azure

`definition` takes the JSON in any of the three shapes Azure gives you, so there is nothing to
reshape by hand and no way to get the wrapping wrong:

| Copied from | Shape |
|---|---|
| Designer, Logic app code view | `{"definition": {...}, "parameters": {...}}` |
| `az rest`, `az logic workflow show`, the workflow resource inside Export template | `{"properties": {"definition": {...}, ...}, "id": ..., "name": ...}` |
| Another template in this shape | the bare definition, `{"$schema": ..., "triggers": ..., "actions": ...}` |

The module unwraps the outer two and deploys the definition inside; a workflow definition has no
top-level `definition` or `properties` key of its own, so the unwrap is unambiguous.

A wrapper's own `parameters` block is adopted. It holds the source environment's values, so a paste
deploys unchanged.

Precedence, lowest to highest: a `defaultValue` inside the definition, then whatever the wrapper
carried, then the `parameters` input, then the generated `$connections`. So naming a parameter in
`parameters` always overrides what arrived with the paste.

Two things are never adopted, each for cause:

- **`$connections`**, because the wrapper's copy names the source environment's connection
  resources. This module generates the whole value from the `connections` input instead.
- **Secrets**, which is every parameter that is not a `String`, `Int`, `Float`, `Bool`, `Object` or
  `Array`. Capitals make no difference: `securestring` is a secret too. Azure leaves these values out
  of an export, but one that somebody typed into the paste would land in the plan output and the
  state's `body`. Give it in `parameters` with the type `SecureString` or `SecureObject`, in these
  capitals, which sends it through `sensitive_body`. Without a value there the plan is refused. If the
  parameter has a `defaultValue`, the workflow deploys with that instead: a check warns when the paste
  holds a value, but not when there is none.

A bare definition contributes nothing here: its top-level `parameters` is its declarations, not
values.

Anything still without a value fails the plan rather than the apply, because the engine rejects a
valueless parameter outright (`InvalidTemplate`, "the value for the workflow parameter ... is not
provided"), and `$connections` left unwired trips a check.

The portal's read-back fields survive the round trip untouched: `evaluatedRecurrence` on a
Recurrence trigger deploys as pasted, so there is nothing to strip by hand before committing the
template.

So the round trip is: build it in the designer, open the code view, paste the whole thing into
`templates/<name>.json.tftpl`, ctrl+F the values Terraform owns into `${tokens}`, plan. Keep the paste
in that file rather than in the configuration itself: when Terraform refuses a definition that is
written in a `.tf` file, the error quotes it, secrets included.

## Usage

```hcl
module "playbooks" {
  source  = "libre-devops/logic-app-workflow/azapi"
  version = "~> 4.0"

  resource_group_id = module.rg.ids["rg-ldo-uks-prd-001"]
  location          = "uksouth"
  tags              = module.tags.tags

  diagnostics = { log_analytics_workspace_id = module.law.workspace_ids["log-ldo-uks-prd-001"] }

  shared_connections = {
    "azuresentinel" = {
      connection_id         = module.api_connection.api_connection_ids["azuresentinel"]
      managed_api_id        = module.api_connection.api_connections["azuresentinel"].managed_api_id
      managed_identity_auth = true
    }
  }

  workflows = {
    "logic-ldo-uks-prd-001" = {
      title = "HTTP - Acknowledge a dispatch and comment on the Sentinel incident"

      definition = templatefile("${path.module}/templates/incident-ack.json.tftpl", {
        comment_prefix = var.comment_prefix
      })

      parameters = {
        comment_suffix     = { type = "String", value = "(automated acknowledgement)" }
        notify_webhook_url = { type = "SecureString", value = var.notify_webhook_url }
      }

      callback_trigger_name = "manual"
    }
  }
}
```

## Identity

Each workflow gets a system-assigned managed identity unless its `identity` says otherwise:

- unset: `SystemAssigned`.
- `{ type = "None" }`: no identity. It is sent as identity type `None`, which removes an identity
  the workflow already has.
- `{ type = "UserAssigned", identity_ids = [...] }`: the user-assigned identity. Name it in
  `connections_identity_id` when the workflow has managed identity authenticated connections.

A Consumption workflow has one identity type at a time, so `"SystemAssigned, UserAssigned"` is
refused. `None` is refused on a workflow with managed identity authenticated connections, which
need an identity. `identity_ids` is required for `UserAssigned` and refused for the other types.
The `identities` output gives each workflow's principal id for role assignments; the module assigns
no roles.

## Upgrading from 4.7.0 to 4.7.1

This concerns you if a definition you pasted holds the value of a secret. 4.4.0 to 4.7.0 knew the secure
types only as `SecureString` and `SecureObject`, so with other capitals, such as `securestring`, the value
went into the plan and the state in plain text. For a parameter that is declared as `String` and given in
`parameters` as `SecureString`, the pasted value went there and so did the given one, because Azure returns
the value of a `String`.

1. Change the secret. Older versions of the state keep the old value.
2. Give the new value in `parameters` with the type `SecureString` or `SecureObject`, delete the old one
   from the paste, and declare the parameter with the same type in the definition. Until then the plan is
   refused or a check warns.
3. If the plan then does not change that workflow, the old value is still in the current state. Plan and
   apply once with the environment variable `ARM_IGNORE_NO_OP_CHANGES=false`, or change the workflow's
   `title`. That plan prints the old value.

The check also finds secrets that nobody pasted: in a `defaultValue`, in `allowedValues`, or given in
`parameters` with a plain type. Those are in the state in plain text too, so change them as well.

## Upgrading from 4.5.0 to 4.6.0

A workflow that does not set `identity` plans as it did: it already had a system-assigned identity,
so nothing changes in place. The `identity` input changes in three ways:

- `identity = { type = "None" }` gives a workflow no identity.
- `identity.type` is required when `identity` is set: `identity = {}` fails the plan, so remove it
  (unset is system-assigned).
- `identity_ids` is a list rather than a set (a set still converts), and it is refused on a
  `SystemAssigned` identity, where 4.5.0 ignored it.

## Examples

- [`examples/minimal`](./examples/minimal) - one workflow from a portal-shaped template with a
  single scalar token: a daily Recurrence trigger and a Compose action.
- [`examples/complete`](./examples/complete) - the estate shape: a real V1 Sentinel connection
  with managed identity auth, typed parameters including a SecureString, diagnostics, an AAD open
  authentication policy on the trigger, and the callback URL output. Its second workflow is the
  paste-in path: an unedited portal code view export, wrapper and all, with one ctrl+F token.

Consumption workflows cost nothing at rest, so the examples are safe to apply. CI applies and then
destroys them on manual dispatch.

## Terraform policy

[`policies`](./policies) holds [Terraform policies](https://developer.hashicorp.com/terraform/policy) for
the resources this module manages. In an HCP Terraform or Terraform Enterprise policy set they check
every plan, whichever module or resource block a resource comes from.

| Policy | Resource | What it asks for |
|--------|----------|------------------|
| `logic_app_workflow_secret_values_not_in_state` | `azapi_resource` | Move the values of SecureString and SecureObject parameters from body to `sensitive_body`, so that they are not stored in state. In the Libre DevOps module, give the value in parameters with the type SecureString or SecureObject. |
| `logic_app_workflow_secrets_not_in_definition` | `azapi_resource` | Remove `defaultValue` and `allowedValues` from the SecureString and SecureObject parameters in definition, so that no secret is stored in state with it. Give the value in `sensitive_body`, which is where the Libre DevOps module puts a secure value from parameters. |

They warn and never stop a run, and the module works the same without them. To use them, copy the
folder at a release tag into the repository behind your policy set, and raise `enforcement_level` on
the ones that should stop a run. They need Terraform 1.17 or later. `just policy` checks them with
[`tfpolicy`](https://developer.hashicorp.com/terraform/policy/install), and the
[Terraform policy standards](https://libredevops.org/docs/documents/terraform-policy-standards) say how
they are written.

## Developing

Local work needs **PowerShell 7+** and **[`just`](https://github.com/casey/just)**, because the recipes
wrap the [LibreDevOpsHelpers](https://www.powershellgallery.com/packages/LibreDevOpsHelpers)
PowerShell module (the same engine the `libre-devops/terraform-azure` action runs in CI). Install
just with `brew install just`, or `uv tool add rust-just` then `uv run just <recipe>`.

Run `just` to list recipes: `just update-ldo-pwsh`, `just validate`, `just scan`,
`just pwsh-analyze`, `just test`, `just policy` (the Terraform policies and their tests; needs
tfpolicy), and `just docs`. The `plan`/`apply`/`destroy` recipes run an example against the
remote state, and `just e2e [minimal|complete]` applies then always destroys one. Releasing is
also `just`: `just increment-release [patch|minor|major]` bumps, tags, and publishes a GitHub
release, and the Terraform Registry picks up the tag.

## Security scan exceptions

This module is scanned with [Trivy](https://github.com/aquasecurity/trivy); HIGH and CRITICAL
findings fail the build. Any waiver is a deliberate, reviewed decision, never a way to quiet a
finding that should be fixed. Waivers live in [`.trivyignore.yaml`](./.trivyignore.yaml) (the
machine-applied source of truth, passed to Trivy with `--ignorefile`) and are mirrored in the table
below so the reason is auditable.

| Trivy ID | Resource | Finding | Justification |
|----------|----------|---------|---------------|
| _None_   |          |         |               |

To add an exception: add an entry to `.trivyignore.yaml` (`id`, optional `paths` to scope it, and a
`statement` recording why), then add a matching row here. Both the file and this table are reviewed
in the pull request.

## Reference

The Requirements, Providers, Inputs, Outputs, and Resources below are generated by `terraform-docs`.
