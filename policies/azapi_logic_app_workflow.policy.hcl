# These keep the secrets of a Consumption Logic App out of Terraform state. In an HCP Terraform or
# Terraform Enterprise policy set they check every Microsoft.Logic/workflows written with azapi_resource,
# whichever module or resource block it comes from.
policy {
  required_providers {
    azapi = {
      source  = "Azure/azapi"
      version = ">= 2.5.0, < 3.0.0"
    }
  }
}

resource_policy "azapi_resource" "logic_app_workflow_secret_values_not_in_state" {
  enforcement_level = "advisory"

  # Azure compares resource types without case.
  filter = core::startswith(core::lower(attrs.type), "microsoft.logic/workflows@")

  locals {
    # Only names and types are read here, because a plan may not know every value yet.
    secure = [
      for name in core::try(core::keys(attrs.body.properties.definition.parameters), []) : name
      if core::contains(["securestring", "secureobject"], core::lower(core::try(attrs.body.properties.definition.parameters[name].type, "")))
    ]
    value_in_body = core::anytrue([for name in local.secure : core::try(attrs.body.properties.parameters[name].value != null, false)])
  }

  enforce {
    condition     = local.value_in_body == false
    error_message = "Move the values of SecureString and SecureObject parameters from body to sensitive_body, so that they are not stored in state. In the Libre DevOps module, write the type as SecureString or SecureObject, both in parameters and in the definition."
  }
}

resource_policy "azapi_resource" "logic_app_workflow_secrets_not_in_definition" {
  enforcement_level = "advisory"

  filter = core::startswith(core::lower(attrs.type), "microsoft.logic/workflows@")

  locals {
    secure = [
      for name in core::try(core::keys(attrs.body.properties.definition.parameters), []) : name
      if core::contains(["securestring", "secureobject"], core::lower(core::try(attrs.body.properties.definition.parameters[name].type, "")))
    ]
    # An empty default holds no secret, and the designer needs one to show the parameter.
    without_default = core::alltrue([
      for name in local.secure : core::contains(["null", "\"\"", "{}"], core::jsonencode(core::try(attrs.body.properties.definition.parameters[name].defaultValue, null)))
    ])
    without_allowed_values = core::alltrue([
      for name in local.secure : core::contains(["null", "[]"], core::jsonencode(core::try(attrs.body.properties.definition.parameters[name].allowedValues, null)))
    ])
  }

  enforce {
    condition     = core::alltrue([local.without_default, local.without_allowed_values])
    error_message = "Remove defaultValue and allowedValues from the SecureString and SecureObject parameters in definition, so that no secret is stored in state with it. Give the value in sensitive_body, which is where the Libre DevOps module puts a secure value from parameters."
  }
}
