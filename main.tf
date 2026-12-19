# Consumption Logic App workflows deployed WHOLE through azapi: one PUT carries the definition
# (the portal code-view export, normally rendered by templatefile), the workflow parameter values,
# the generated $connections parameter and the identity, so the authored artefact IS the deployed
# artefact. Design facts this module encodes (all proven live in the Libre DevOps SOC estate):
#   - runAfter is the only execution graph. There is no per-trigger/per-action resource split, so
#     no second depends_on graph to keep in lockstep with it and no four-resources-per-playbook
#     scatter.
#   - Lifecycle is whole-workflow: create, update and destroy PUT/DELETE the workflow itself. A
#     concurrency-singleton trigger can therefore never hit CannotDisableTriggerConcurrency; that
#     trap only exists when a trigger is PATCHed out of a live definition individually.
#   - Consumption accepts ONLY V1 Microsoft.Web/connections (V1 connections also reject access
#     policies). Managed identity auth on a managed connector is the connection's
#     parameterValueType "Alternative" PLUS the connectionProperties.authentication block inside
#     the $connections parameter value, which this module generates.
locals {
  # System-assigned unless the caller says otherwise: identity = { type = "None" } opts out.
  identities = {
    for k, w in var.workflows : k => (
      w.identity == null ? { type = "SystemAssigned", identity_ids = tolist(null) } :
      w.identity.type == "None" ? null : w.identity
    )
  }

  # Decoded once, and UNWRAPPED: three shapes are accepted, because all three are what you get when
  # you copy a working workflow out of Azure.
  #   bare definition       {"$schema": ..., "contentVersion": ..., "triggers": {}, "actions": {}}
  #   portal code view      {"definition": {...}, "parameters": {...}}
  #   ARM resource GET      {"properties": {"definition": {...}, ...}, "id": ..., "name": ...}
  # Only the definition is taken. Parameter VALUES carried by the outer two shapes belong to the
  # SOURCE environment (live connection ids, a resolved $connections block, a secret someone typed
  # into the designer); Terraform owns values through the parameters and connections inputs, so
  # importing them would deploy another environment's state and hide secrets in a template file.
  # A workflow definition has no top-level "definition" or "properties" key of its own, so the
  # unwrap is unambiguous. The definition still deploys VERBATIM once unwrapped: never reshaped,
  # so a portal export diffs cleanly against the rendered template.
  definitions = {
    for k, w in var.workflows : k => try(
      jsondecode(w.definition).properties.definition,
      jsondecode(w.definition).definition,
      jsondecode(w.definition),
      {},
    )
  }

  # Values the WRAPPER carried, keyed by workflow, when the paste actually WAS a wrapper.
  #
  # Two for-expressions rather than one conditional, for a reason that matters: a BARE definition's
  # top-level "parameters" is its DECLARATIONS, not values, and reading those as values is the
  # classic unwrap trap. Each expression selects on the shape that matched and takes values from
  # that shape only, so a bare definition contributes nothing.
  arm_wrapper_values = {
    for k, w in var.workflows : k => try(jsondecode(w.definition).properties.parameters, {})
    if can(jsondecode(w.definition).properties.definition)
  }

  code_view_wrapper_values = {
    for k, w in var.workflows : k => try(jsondecode(w.definition).parameters, {})
    if !can(jsondecode(w.definition).properties.definition) && can(jsondecode(w.definition).definition)
  }

  # The wrapper's values, filtered to what is safe and meaningful to adopt. Accepting the wrapper
  # shape and then discarding the half that makes it deployable is incoherent: a portal export
  # carries every value its definition declares, so a paste should just work.
  #
  # Three exclusions, each for cause:
  #   $connections               this module generates it whole from the connections input, and the
  #                              wrapper's copy names the SOURCE environment's connection resources.
  #   SecureString/SecureObject  a secret typed into the designer would otherwise land in a template
  #                              file, the plan output and the state's body. Secure values ride
  #                              sensitive_body and stay an explicit input, so a secure declaration
  #                              carrying only a wrapper value is still rejected at plan.
  #   anything undeclared        a wrapper lists what the SOURCE environment supplied, which can
  #                              outlive the declaration it belonged to.
  wrapper_parameter_values = {
    for k, w in var.workflows : k => {
      for p_name, p in merge(
        try(local.arm_wrapper_values[k], {}),
        try(local.code_view_wrapper_values[k], {}),
      ) : p_name => { value = p.value }
      if p_name != "$connections"
      && contains(try(keys(p), []), "value")
      && contains(keys(try(local.definitions[k].parameters, {})), p_name)
      && !contains(["SecureString", "SecureObject"], try(local.definitions[k].parameters[p_name].type, ""))
    }
  }

  # Effective connections: the shared estate set merged under each workflow's own (same-key
  # workflow entries win); a workflow with use_shared_connections = false keeps only its own.
  effective_connections = {
    for k, w in var.workflows : k => merge(
      w.use_shared_connections ? var.shared_connections : {},
      w.connections,
    )
  }

  # The $connections parameter VALUE, the shape managed connector action bodies reference as
  # @parameters('$connections')['<api name>']['connectionId']. The DECLARATION stays in the
  # definition, exactly where the portal exports it.
  connections_parameter_value = {
    for k, w in var.workflows : k => {
      for api_name, c in local.effective_connections[k] : api_name => merge(
        {
          connectionId   = c.connection_id
          connectionName = coalesce(c.connection_name, api_name)
          id             = c.managed_api_id
        },
        c.managed_identity_auth ? {
          connectionProperties = {
            authentication = merge(
              { type = "ManagedServiceIdentity" },
              w.connections_identity_id != null ? { identity = w.connections_identity_id } : {},
            )
          }
        } : {},
      )
    } if length(local.effective_connections[k]) > 0
  }

  # Parameter values arrive as strings (the input convention shared with the azurerm shell
  # module) and are converted here to the real JSON types the ARM parameters block carries.
  # One homogeneous sub-map per declared type, merged: a single ternary chain would mix result
  # types (object vs string) and fail Terraform's conditional type unification.
  # Secure values are split out to ride sensitive_body, so they never sit in the plan output or
  # the state's body attribute.
  parameter_values = {
    for k, w in var.workflows : k => merge(
      { for p_name, p in w.parameters : p_name => { value = p.value } if p.type == "String" },
      { for p_name, p in w.parameters : p_name => { value = tonumber(p.value) } if contains(["Int", "Float"], p.type) },
      { for p_name, p in w.parameters : p_name => { value = p.value == "true" } if p.type == "Bool" },
      { for p_name, p in w.parameters : p_name => { value = jsondecode(p.value) } if contains(["Object", "Array"], p.type) },
    )
  }

  secure_parameter_values = {
    for k, w in var.workflows : k => merge(
      { for p_name, p in w.parameters : p_name => { value = p.value } if p.type == "SecureString" },
      { for p_name, p in w.parameters : p_name => { value = jsondecode(p.value) } if p.type == "SecureObject" },
    )
  }

  # Precedence, lowest to highest: a defaultValue inside the definition (applied by the engine when
  # nothing is provided), then any value the wrapper carried, then the explicit parameters input,
  # then the generated $connections. So a paste works untouched, and naming a parameter in the
  # parameters input always overrides what came in with it.
  workflow_parameters = {
    for k, w in var.workflows : k => merge(
      local.wrapper_parameter_values[k],
      local.parameter_values[k],
      contains(keys(local.connections_parameter_value), k) ? { "$connections" = { value = local.connections_parameter_value[k] } } : {},
    )
  }

  # properties.accessControl, mapped from the same input shape the azurerm shell module takes.
  access_control = {
    for k, w in var.workflows : k => w.access_control == null ? null : merge(
      w.access_control.action_allowed_ips != null ? {
        actions = { allowedCallerIpAddresses = [for ip in coalesce(w.access_control.action_allowed_ips, []) : { addressRange = ip }] }
      } : {},
      w.access_control.content_allowed_ips != null ? {
        contents = { allowedCallerIpAddresses = [for ip in coalesce(w.access_control.content_allowed_ips, []) : { addressRange = ip }] }
      } : {},
      w.access_control.workflow_management_allowed_ips != null ? {
        workflowManagement = { allowedCallerIpAddresses = [for ip in coalesce(w.access_control.workflow_management_allowed_ips, []) : { addressRange = ip }] }
      } : {},
      w.access_control.trigger != null ? {
        triggers = merge(
          # Written only when set: an empty list means "other Logic Apps only" to the platform, so
          # leaving it out is the only way to let the token or SAS alone be the gate.
          w.access_control.trigger.allowed_ips != null ? {
            allowedCallerIpAddresses = [for ip in w.access_control.trigger.allowed_ips : { addressRange = ip }]
          } : {},
          length(try(w.access_control.trigger.open_authentication_policies, {})) > 0 ? {
            openAuthenticationPolicies = {
              policies = {
                for pol_name, pol in w.access_control.trigger.open_authentication_policies : pol_name => {
                  type   = "AAD"
                  claims = [for c_name, c_value in pol.claims : { name = c_name, value = c_value }]
                }
              }
            }
          } : {},
          # Emitted only when disabling: omission means the platform default (SAS on).
          try(w.access_control.trigger.sas_authentication_enabled, true) ? {} : {
            sasAuthenticationPolicy = { state = "Disabled" }
          },
        )
      } : {},
    )
  }
}

# Tier 0: every workflow that does not dispatch to a sibling. (Tier 1 below deploys after these:
# ARM validates a native Workflow dispatch action's TARGET at PUT time with NestedWorkflowNotFound,
# proven live, and sibling references are CONSTRUCTED ids that carry no Terraform edge.)
resource "azapi_resource" "this" {
  for_each = { for k, w in var.workflows : k => w if w.deploy_tier == 0 }

  type      = "Microsoft.Logic/workflows@${var.api_version}"
  name      = each.key
  parent_id = var.resource_group_id
  location  = var.location
  # The title is not optional furniture: hidden-title is what the portal renders as the subtitle,
  # and the standard requires it on every Logic App.
  tags = merge(var.tags, coalesce(each.value.tags, {}), { "hidden-title" = each.value.title })

  schema_validation_enabled = var.schema_validation_enabled

  response_export_values  = each.value.response_export_values
  ignore_missing_property = each.value.ignore_missing_property
  ignore_null_property    = each.value.ignore_null_property
  ignore_casing           = each.value.ignore_casing

  dynamic "identity" {
    for_each = local.identities[each.key] == null ? [] : [local.identities[each.key]]
    content {
      type         = identity.value.type
      identity_ids = identity.value.identity_ids
    }
  }

  body = {
    properties = merge(
      {
        state      = each.value.enabled ? "Enabled" : "Disabled"
        definition = local.definitions[each.key]
      },
      length(local.workflow_parameters[each.key]) > 0 ? { parameters = local.workflow_parameters[each.key] } : {},
      each.value.integration_account_id != null ? { integrationAccount = { id = each.value.integration_account_id } } : {},
      each.value.access_control != null ? { accessControl = local.access_control[each.key] } : {},
    )
  }

  # Secure parameter values are merge-patched into the PUT at request time and never appear in
  # the plan output or the state's body. sensitive_body_version is deliberately NOT exposed:
  # workflows update by FULL PUT, and the version map's semantics omit unchanged-version paths
  # from the request, which would strip the secure parameter values off the workflow on every
  # unrelated update. Without a version map the provider hashes the value into private state, so
  # a rotated secret is still detected and the full sensitive_body rides every create and update
  # (verified against the provider source, unmarshalSensitiveBody / ephemeralBodyChangeInPlan).
  sensitive_body = length(local.secure_parameter_values[each.key]) > 0 ? {
    properties = { parameters = local.secure_parameter_values[each.key] }
  } : null

}

# Tier 1: workflows whose definitions dispatch to siblings; deploys only after every tier-0
# workflow exists. Keep this block textually in lockstep with azapi_resource.this above (the only
# differences are the resource name, the for_each filter and the depends_on).
resource "azapi_resource" "late" {
  for_each = { for k, w in var.workflows : k => w if w.deploy_tier == 1 }

  type      = "Microsoft.Logic/workflows@${var.api_version}"
  name      = each.key
  parent_id = var.resource_group_id
  location  = var.location
  # The title is not optional furniture: hidden-title is what the portal renders as the subtitle,
  # and the standard requires it on every Logic App.
  tags = merge(var.tags, coalesce(each.value.tags, {}), { "hidden-title" = each.value.title })

  schema_validation_enabled = var.schema_validation_enabled

  response_export_values  = each.value.response_export_values
  ignore_missing_property = each.value.ignore_missing_property
  ignore_null_property    = each.value.ignore_null_property
  ignore_casing           = each.value.ignore_casing

  dynamic "identity" {
    for_each = local.identities[each.key] == null ? [] : [local.identities[each.key]]
    content {
      type         = identity.value.type
      identity_ids = identity.value.identity_ids
    }
  }

  body = {
    properties = merge(
      {
        state      = each.value.enabled ? "Enabled" : "Disabled"
        definition = local.definitions[each.key]
      },
      length(local.workflow_parameters[each.key]) > 0 ? { parameters = local.workflow_parameters[each.key] } : {},
      each.value.integration_account_id != null ? { integrationAccount = { id = each.value.integration_account_id } } : {},
      each.value.access_control != null ? { accessControl = local.access_control[each.key] } : {},
    )
  }

  # Secure parameter values are merge-patched into the PUT at request time and never appear in
  # the plan output or the state's body. sensitive_body_version is deliberately NOT exposed:
  # workflows update by FULL PUT, and the version map's semantics omit unchanged-version paths
  # from the request, which would strip the secure parameter values off the workflow on every
  # unrelated update. Without a version map the provider hashes the value into private state, so
  # a rotated secret is still detected and the full sensitive_body rides every create and update
  # (verified against the provider source, unmarshalSensitiveBody / ephemeralBodyChangeInPlan).
  sensitive_body = length(local.secure_parameter_values[each.key]) > 0 ? {
    properties = { parameters = local.secure_parameter_values[each.key] }
  } : null

  depends_on = [azapi_resource.this]
}

# Tier 2: dispatchers whose targets are themselves tier 1 (a router invoking a handler that
# carries its own dispatch hook). Keep this block textually in lockstep with the two above.
resource "azapi_resource" "last" {
  for_each = { for k, w in var.workflows : k => w if w.deploy_tier == 2 }

  type      = "Microsoft.Logic/workflows@${var.api_version}"
  name      = each.key
  parent_id = var.resource_group_id
  location  = var.location
  # The title is not optional furniture: hidden-title is what the portal renders as the subtitle,
  # and the standard requires it on every Logic App.
  tags = merge(var.tags, coalesce(each.value.tags, {}), { "hidden-title" = each.value.title })

  schema_validation_enabled = var.schema_validation_enabled

  response_export_values  = each.value.response_export_values
  ignore_missing_property = each.value.ignore_missing_property
  ignore_null_property    = each.value.ignore_null_property
  ignore_casing           = each.value.ignore_casing

  dynamic "identity" {
    for_each = local.identities[each.key] == null ? [] : [local.identities[each.key]]
    content {
      type         = identity.value.type
      identity_ids = identity.value.identity_ids
    }
  }

  body = {
    properties = merge(
      {
        state      = each.value.enabled ? "Enabled" : "Disabled"
        definition = local.definitions[each.key]
      },
      length(local.workflow_parameters[each.key]) > 0 ? { parameters = local.workflow_parameters[each.key] } : {},
      each.value.integration_account_id != null ? { integrationAccount = { id = each.value.integration_account_id } } : {},
      each.value.access_control != null ? { accessControl = local.access_control[each.key] } : {},
    )
  }

  # Secure parameter values are merge-patched into the PUT at request time and never appear in
  # the plan output or the state's body. sensitive_body_version is deliberately NOT exposed:
  # workflows update by FULL PUT, and the version map's semantics omit unchanged-version paths
  # from the request, which would strip the secure parameter values off the workflow on every
  # unrelated update. Without a version map the provider hashes the value into private state, so
  # a rotated secret is still detected and the full sensitive_body rides every create and update
  # (verified against the provider source, unmarshalSensitiveBody / ephemeralBodyChangeInPlan).
  sensitive_body = length(local.secure_parameter_values[each.key]) > 0 ? {
    properties = { parameters = local.secure_parameter_values[each.key] }
  } : null

  depends_on = [azapi_resource.this, azapi_resource.late]
}


# The per-workflow diagnostic setting (allLogs to Log Analytics) every production playbook
# carries; named diag-<workflow> per the naming convention unless overridden. Driven through
# azapi so the module needs no second provider.
locals {
  # Both tiers, one map: everything downstream (diagnostics, callback URLs, outputs) is
  # tier-agnostic.
  workflow_resources = merge(azapi_resource.this, azapi_resource.late, azapi_resource.last)
}

resource "azapi_resource" "diagnostics" {
  # The filter checks OBJECT presence (plan-known), never the workspace id value (unknown when
  # the workspace is created in the same apply): for_each keys must stay plan-known.
  for_each = {
    for k, w in var.workflows : k => (
      w.diagnostics != null ? w.diagnostics : { log_analytics_workspace_id = var.diagnostics.log_analytics_workspace_id, name = null }
    ) if w.diagnostics_enabled && (w.diagnostics != null || var.diagnostics != null)
  }

  type      = "Microsoft.Insights/diagnosticSettings@${var.diagnostics_api_version}"
  name      = coalesce(each.value.name, "diag-${each.key}")
  parent_id = local.workflow_resources[each.key].id

  schema_validation_enabled = var.schema_validation_enabled

  body = {
    properties = {
      workspaceId = each.value.log_analytics_workspace_id
      logs = [
        {
          categoryGroup = "allLogs"
          enabled       = true
        }
      ]
    }
  }
}

# The invoke URL (SAS) of the named trigger, for action group receivers and external callers.
# listCallbackUrl is a POST data-plane-shaped action on the management API, so it is a data
# source, refreshed on every plan.
data "azapi_resource_action" "callback_url" {
  for_each = { for k, w in var.workflows : k => w.callback_trigger_name if w.callback_trigger_name != null }

  type        = "Microsoft.Logic/workflows/triggers@${var.api_version}"
  resource_id = "${local.workflow_resources[each.key].id}/triggers/${each.value}"
  action      = "listCallbackUrl"
  method      = "POST"

  response_export_values = ["*"]
}
