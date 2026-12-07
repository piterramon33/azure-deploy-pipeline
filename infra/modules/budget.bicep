param name string

@description('Monthly amount in the billing currency of the subscription.')
@minValue(1)
param amount int

@description('First day of a month, formatted yyyy-MM-01. Cannot be changed after creation.')
param startDate string

@description('Recipients of the alert e-mails.')
param contactEmails array

// Scoped to the resource group, so the budget tracks exactly one environment.
// Note: budgets are not a taggable resource type.
resource budget 'Microsoft.Consumption/budgets@2023-11-01' = {
  name: name
  properties: {
    category: 'Cost'
    amount: amount
    timeGrain: 'Monthly'
    timePeriod: {
      startDate: startDate
    }
    notifications: {
      actualOver80Percent: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 80
        thresholdType: 'Actual'
        contactEmails: contactEmails
      }
      forecastOver100Percent: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 100
        thresholdType: 'Forecasted'
        contactEmails: contactEmails
      }
    }
  }
}

output name string = budget.name
