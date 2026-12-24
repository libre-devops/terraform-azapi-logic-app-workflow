policytest {
  targets = ["azapi_logic_app_workflow.policy.hcl"]
}

locals {
  workflow = "Microsoft.Logic/workflows@2019-05-01"
}

# What the module builds when only the required inputs are given.
resource "azapi_resource" "module_defaults" {
  attrs = {
    type = local.workflow
    body = {
      properties = {
        state = "Enabled"
        definition = {
          contentVersion = "1.0.0.0"
          parameters     = {}
          triggers       = { Recurrence_daily = { type = "Recurrence" } }
          actions        = { Compose_greeting = { type = "Compose", inputs = "hello" } }
        }
      }
    }
  }
}

# What the module builds from one plain value and one secret: the secret is in sensitive_body, which
# is write-only.
resource "azapi_resource" "secret_in_sensitive_body" {
  attrs = {
    type = local.workflow
    body = {
      properties = {
        definition = {
          parameters = {
            severity    = { type = "String", defaultValue = "High", allowedValues = ["High", "Low"] }
            webhook_url = { type = "SecureString" }
          }
        }
        parameters = { severity = { value = "Low" } }
      }
    }
  }
}

# The designer needs a default to show the parameter. An empty one holds no secret.
resource "azapi_resource" "empty_defaults" {
  attrs = {
    type = local.workflow
    body = {
      properties = {
        definition = {
          parameters = {
            webhook_url = { type = "SecureString", defaultValue = "", allowedValues = [] }
            credentials = { type = "SecureObject", defaultValue = {} }
          }
        }
      }
    }
  }
}

resource "azapi_resource" "definition_without_parameters" {
  attrs = {
    type = local.workflow
    body = { properties = { definition = { contentVersion = "1.0.0.0" } } }
  }
}

resource "azapi_resource" "parameters_are_null" {
  attrs = {
    type = local.workflow
    body = { properties = { definition = { parameters = null }, parameters = null } }
  }
}

resource "azapi_resource" "secret_value_in_body" {
  expect_failure = true
  attrs = {
    type = local.workflow
    body = {
      properties = {
        definition = { parameters = { webhook_url = { type = "SecureString" } } }
        parameters = { webhook_url = { value = "example" } }
      }
    }
  }
}

resource "azapi_resource" "secret_object_in_body" {
  expect_failure = true
  attrs = {
    type = local.workflow
    body = {
      properties = {
        definition = { parameters = { credentials = { type = "SecureObject" } } }
        parameters = { credentials = { value = { password = "example" } } }
      }
    }
  }
}

resource "azapi_resource" "secret_as_default" {
  expect_failure = true
  attrs = {
    type = local.workflow
    body = {
      properties = {
        definition = { parameters = { webhook_url = { type = "SecureString", defaultValue = "example" } } }
      }
    }
  }
}

resource "azapi_resource" "secret_object_as_default" {
  expect_failure = true
  attrs = {
    type = local.workflow
    body = {
      properties = {
        definition = { parameters = { credentials = { type = "SecureObject", defaultValue = { password = "example" } } } }
      }
    }
  }
}

resource "azapi_resource" "secret_as_allowed_value" {
  expect_failure = true
  attrs = {
    type = local.workflow
    body = {
      properties = {
        definition = { parameters = { webhook_url = { type = "SecureString", allowedValues = ["example"] } } }
      }
    }
  }
}

# Azure takes the resource type and the parameter type in any case, and so do the policies.
resource "azapi_resource" "types_in_lower_case" {
  expect_failure = true
  attrs = {
    type = "microsoft.logic/workflows@2019-05-01"
    body = {
      properties = {
        definition = { parameters = { webhook_url = { type = "securestring" } } }
        parameters = { webhook_url = { value = "example" } }
      }
    }
  }
}

# Other azapi resources are left alone.
resource "azapi_resource" "something_else" {
  attrs = {
    type = "Microsoft.Resources/deployments@2024-03-01"
    body = {
      properties = {
        definition = { parameters = { webhook_url = { type = "SecureString", defaultValue = "example" } } }
        parameters = { webhook_url = { value = "example" } }
      }
    }
  }
}
