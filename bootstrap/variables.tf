variable "region" {
  description = "AWS region for all flightdeck resources"
  type        = string
  default     = "us-east-1"
}

variable "parent_zone_name" {
  description = "Existing Route53 zone delegated from. DATA SOURCE ONLY apart from the single NS delegation record (spec 5b)."
  type        = string
  default     = "robertpuffe.com"
}

variable "subdomain" {
  description = "Child zone label under the parent zone; apps live at <name>.<subdomain>.<parent_zone_name>"
  type        = string
  default     = "fd"
}

variable "github_owner" {
  description = "GitHub owner containing the registered repositories trusted by their per-app OIDC deploy roles"
  type        = string
  default     = "rpuffe"
}

variable "github_owner_id" {
  description = "Immutable GitHub database ID for github_owner, used by repositories with immutable OIDC subject claims"
  type        = string
  default     = "153844170"

  validation {
    condition     = can(regex("^[0-9]+$", var.github_owner_id))
    error_message = "github_owner_id must be a numeric GitHub database ID."
  }
}

variable "apps" {
  description = "THE app registry: adding a name here creates per-app IAM and dev/prod ECR resources when bootstrap is re-applied. Everything else is app-repo-side."
  type        = list(string)
  default     = ["golf", "studio", "partyquest", "range-rat", "lookers", "grocery", "mykitchen", "emberwake", "duct-tape", "bottomless"]
}

variable "idle_sleep_minutes" {
  description = "Minutes without ALB requests after which a running service is scaled to 0 by the idle-sleep schedule. Wake it again from the wake endpoint, `make start`, or a deploy. 0 disables idle sleep (removes the schedule and makes the Lambda action a no-op)."
  type        = number
  default     = 30

  validation {
    condition     = var.idle_sleep_minutes == 0 || (var.idle_sleep_minutes >= 20 && var.idle_sleep_minutes <= 1440)
    error_message = "idle_sleep_minutes must be 0 (disabled) or between 20 and 1440 (10-minute sweep cadence plus metric lag)."
  }
}

variable "morning_warmup_services" {
  description = "ECS service names started every morning by the optional warm-up schedule. Service names, not app names: an app registered in var.apps runs as both <name> and <name>-dev, and only the ones listed here are warmed — everything else stays asleep until a deploy, `make start`, or the wake endpoint brings it up. Default [] (no schedule): with idle sleep on, a warmed-but-unvisited service is put back to sleep anyway, so list a service here only when a fast first visit is worth its whole warm window."
  type        = list(string)
  default     = []

  validation {
    condition     = length(distinct(var.morning_warmup_services)) == length(var.morning_warmup_services)
    error_message = "morning_warmup_services entries must be unique."
  }

  validation {
    condition = alltrue([
      for service in var.morning_warmup_services :
      contains(var.apps, service) || contains([for app in var.apps : "${app}-dev"], service)
    ])
    error_message = "Every morning_warmup_services entry must be a registered app (var.apps) or its -dev service."
  }
}

variable "auto_wake_services" {
  description = "ECS service names whose own address wakes them: while such a service sleeps, its listener rule sends visitors to the scaler's waking page, which opens the app once it is healthy. Service names, not app names (<name> or <name>-dev). Deploy the service on v0.13.0 or later first: the scaler may only change rules that release tags. Every service not listed keeps its listener rule untouched and returns ALB's 503 while asleep. Default [] (off for the whole fleet). Before removing a service from the list, run `make start` and open it once, or redeploy it, so its rule is back on the app."
  type        = list(string)
  default     = []

  validation {
    condition     = length(distinct(var.auto_wake_services)) == length(var.auto_wake_services)
    error_message = "auto_wake_services entries must be unique."
  }

  validation {
    condition = alltrue([
      for service in var.auto_wake_services :
      contains(var.apps, service) || contains([for app in var.apps : "${app}-dev"], service)
    ])
    error_message = "Every auto_wake_services entry must be a registered app (var.apps) or its -dev service."
  }
}

variable "github_repository_ids" {
  description = "Immutable GitHub database IDs keyed by registered app name; required before bootstrap can create that app's deploy role"
  type        = map(string)
  default = {
    golf       = "1297810535"
    studio     = "1304276421"
    partyquest = "1466208737"
    range-rat  = "1469622850"
    lookers    = "1489390119"
    grocery    = "1494048851"
    mykitchen  = "1505001866"
    emberwake  = "1513344709"
    duct-tape  = "1521017046"
    bottomless = "1521160162"
  }

  validation {
    condition = alltrue([
      for repository_id in values(var.github_repository_ids) :
      can(regex("^[0-9]+$", repository_id))
    ])
    error_message = "Every github_repository_ids value must be a numeric GitHub database ID."
  }
}

variable "mail_senders" {
  description = "Apps authorized to send mail through SES, mapped to the exact prod From addresses each may use. Operator-controlled on purpose: an app cannot grant itself sending by editing its own manifest, and an app absent from this map gets no ses:* in its permissions boundary at all — so enabling mail for one app leaves every other app's ceiling byte-identical. The platform-zone dev address is authorized automatically for a listed app and must not be repeated here. Each prod domain must be a verified SES identity: list it in mail_managed_zones to have Terraform verify it, or verify it out of band when its DNS lives elsewhere. Example: { studio = [\"noreply@example.com\"] }"
  type        = map(list(string))
  default     = {}

  validation {
    condition     = length(setsubtract(keys(var.mail_senders), toset(var.apps))) == 0
    error_message = "Every mail_senders key must name an app registered in var.apps."
  }

  validation {
    condition = alltrue([
      for addresses in values(var.mail_senders) : alltrue([
        for address in addresses : can(regex("^[a-z0-9._%+-]+@[a-z0-9.-]+\\.[a-z]{2,}$", address))
      ])
    ])
    error_message = "Every mail_senders address must be a bare lowercase email address with no display name, e.g. billing@example.com."
  }

  validation {
    condition = alltrue([
      for addresses in values(var.mail_senders) : length(addresses) > 0
    ])
    error_message = "An app listed in mail_senders must authorize at least one prod From address; remove the key entirely to revoke sending."
  }
}

variable "mail_managed_zones" {
  description = "Sending domains whose Route53 hosted zone lives in THIS account and should get a Terraform-managed SES identity plus DKIM/SPF/DMARC records. Domains left out of this list still work — they are verified in the SES console and their records added at whatever registrar holds them — this list only automates the ones flightdeck can reach. Each entry must be an apex domain with an existing public hosted zone, and Terraform will create a TXT record at that apex: a domain that already publishes SPF must be left off this list and merged by hand instead. Example: [\"sephrasmusicstudio.com\"]"
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for domain in var.mail_managed_zones : can(regex("^[a-z0-9-]+(\\.[a-z0-9-]+)+$", domain))
    ])
    error_message = "Every mail_managed_zones entry must be a bare lowercase apex domain, e.g. example.com (no scheme, no trailing dot, no address)."
  }

  validation {
    condition     = length(distinct(var.mail_managed_zones)) == length(var.mail_managed_zones)
    error_message = "mail_managed_zones entries must be unique."
  }

  validation {
    condition     = !contains(var.mail_managed_zones, var.parent_zone_name)
    error_message = "mail_managed_zones must not contain the parent zone (var.parent_zone_name). It hosts a live site and is data-source-only apart from the NS delegation record; writing SPF/DMARC there would affect mail flightdeck does not own."
  }

  validation {
    condition     = !contains(var.mail_managed_zones, "${var.subdomain}.${var.parent_zone_name}")
    error_message = "mail_managed_zones must not contain the flightdeck child zone — its SES identity and DNS records are already managed unconditionally in ses.tf."
  }
}

variable "budget_limit_usd" {
  description = "Monthly budget alarm threshold in USD. The always-on floor (ALB, its two public IPv4 addresses, DNS, alarms) is ~$27/mo on its own, so the alarm sits above that to flag compute drift rather than fire permanently."
  type        = string
  default     = "35"
}

variable "alert_email" {
  description = "Email for budget notifications. Set via bootstrap.auto.tfvars (gitignored) — see example.tfvars."
  type        = string
}
