// Health alerts for the API. Deployed only together with the Container App,
// because a metric alert needs its target resource to exist.
//
// Both alerts are metric alerts on platform metrics: no agent, no extra
// ingestion, and a replica count of zero simply means no data and no alert.

param namePrefix string
param tags object

@description('Resource ID of the Container App to watch.')
param containerAppId string

@description('Receives the alert e-mails. Empty: the alerts still fire and show in the portal, but notify no one.')
param contactEmail string = ''

@description('Server errors (HTTP 5xx) in 5 minutes above which the alert fires.')
@minValue(0)
param serverErrorThreshold int = 5

@description('Restarts of a single live replica (cumulative since it started) above which the alert fires.')
@minValue(0)
param restartThreshold int = 2

var notify = !empty(contactEmail)

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = if (notify) {
  name: 'ag-${namePrefix}'
  location: 'global'
  tags: tags
  properties: {
    // Shown in the e-mail subject; at most 12 characters.
    groupShortName: take(namePrefix, 12)
    enabled: true
    emailReceivers: [
      {
        name: 'operator'
        emailAddress: contactEmail
        useCommonAlertSchema: true
      }
    ]
  }
}

var actions = notify ? [{ actionGroupId: actionGroup.id }] : []

resource serverErrors 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'alert-${namePrefix}-5xx'
  location: 'global'
  tags: tags
  properties: {
    description: 'The API answered with HTTP 5xx more than ${serverErrorThreshold} times in 5 minutes.'
    severity: 1
    enabled: true
    scopes: [
      containerAppId
    ]
    evaluationFrequency: 'PT1M'
    windowSize: 'PT5M'
    autoMitigate: true
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          criterionType: 'StaticThresholdCriterion'
          name: 'server-errors'
          metricName: 'Requests'
          dimensions: [
            {
              name: 'statusCodeCategory'
              operator: 'Include'
              values: [
                '5xx'
              ]
            }
          ]
          operator: 'GreaterThan'
          threshold: serverErrorThreshold
          timeAggregation: 'Total'
        }
      ]
    }
    actions: actions
  }
}

// RestartCount is cumulative per replica (since that replica was created), so
// "Maximum" is the highest restart count of any live replica. A crash loop
// crosses the threshold within minutes; the alert clears when that replica is
// replaced, for example by the next revision or by scaling in.
resource restarts 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'alert-${namePrefix}-restarts'
  location: 'global'
  tags: tags
  properties: {
    description: 'A live replica of the API has restarted more than ${restartThreshold} times since it started (crash loop or failing liveness probe).'
    severity: 2
    enabled: true
    scopes: [
      containerAppId
    ]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    autoMitigate: true
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          criterionType: 'StaticThresholdCriterion'
          name: 'replica-restarts'
          metricName: 'RestartCount'
          operator: 'GreaterThan'
          threshold: restartThreshold
          timeAggregation: 'Maximum'
        }
      ]
    }
    actions: actions
  }
}
