// ============================================================================
// infra/containerapps/main.bicep   (TASLAK, Azure'a gonderilmedi)
// DMCShop.Web icin Azure Container Apps pilotu. docs/09-container-apps-pilot.md ile birlikte oku.
//
// Kapsam: yalniz web katmani. SQL Server ve Ollama bu sablonda YOK, mevcut VM'de
// kalir ve baglanti dizesi / adres olarak verilir (bkz. docs, "Bagimlilik konumu").
//
// Kaynaklar: Log Analytics, Container Apps ortami, ortak anahtar halkasi icin
// Azure Files paylasimi, Container App (readiness/liveness/startup probe,
// HTTP olcek kurali, oturum yakinligi, tek revizyon).
//
// Yerel dogrulama (Azure'a dokunmaz):  az bicep build --file infra/containerapps/main.bicep
// ============================================================================

@description('Kaynaklar icin kisa on ek.')
@minLength(3)
param namePrefix string = 'dmcshopca'

@description('Azure bolgesi.')
param location string = resourceGroup().location

@description('Web imaji, ornek: <acr>.azurecr.io/dmcshop-web:1.0.0. Sabit etiket kullan, latest degil.')
param containerImage string

@description('Ozel kayit defteri sunucusu (bos birakilirsa herkese acik imaj varsayilir).')
param registryServer string = ''

@description('Kayit defterinden cekme yetkisi (AcrPull) olan user-assigned identity kaynak kimligi.')
param registryIdentityId string = ''

@description('SQL baglanti dizesi. Salt-okunur web kullanicisi (dmcshop_web) ile, Encrypt=true.')
@secure()
param sqlConnectionString string

@description('Ollama adresi, ornek: http://10.0.0.4:11434 . Genel internete acilmaz, ortama VNet ile baglanilir.')
param ollamaEndpoint string

@description('Ortam icin VNet alt agi (en az /27, Microsoft.App/environments icin delege). Bos: ortam genel agda calisir, VM ozel IP ile erisilemez.')
param infrastructureSubnetId string = ''

@description('Azaltma: en az replika. 1 = soguk baslangic yok, 0 = bosta sifira iner.')
@minValue(0)
@maxValue(10)
param minReplicas int = 1

@description('En cok replika. SQL ve Ollama kapasitesi sinirlar, pilotta 2.')
@minValue(1)
@maxValue(10)
param maxReplicas int = 2

@description('Replika basina es zamanli HTTP istegi esigi. Blazor Server WebSocket baglantilari bu sayiya girmeyebilir, olcumle ayarla.')
param concurrentRequests string = '20'

param tags object = {
  project: 'dmcshop-sql2025'
  purpose: 'container-apps-pilot'
}

var envName = '${namePrefix}-env'
var appName = '${namePrefix}-web'
var logName = '${namePrefix}-log'
var storageName = toLower(take(replace('${namePrefix}${uniqueString(resourceGroup().id)}', '-', ''), 24))
var shareName = 'dpkeys'
var storageLinkName = 'dpkeys'
var useRegistry = !empty(registryServer)

resource logWorkspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: logName
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageName
  location: location
  tags: tags
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
  }
}

resource fileService 'Microsoft.Storage/storageAccounts/fileServices@2023-05-01' = {
  parent: storage
  name: 'default'
}

resource keysShare 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-05-01' = {
  parent: fileService
  name: shareName
  properties: {
    shareQuota: 1
  }
}

resource env 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: envName
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logWorkspace.properties.customerId
        sharedKey: logWorkspace.listKeys().primarySharedKey
      }
    }
    vnetConfiguration: empty(infrastructureSubnetId) ? null : {
      infrastructureSubnetId: infrastructureSubnetId
      internal: false
    }
  }
}

// Anahtar halkasi dizini (DataProtection__KeysPath). Paylasim anahtari ortam depolamasina
// yazilir, uygulama kapsayicisina gecmez.
resource envStorage 'Microsoft.App/managedEnvironments/storages@2024-03-01' = {
  parent: env
  name: storageLinkName
  properties: {
    azureFile: {
      accountName: storage.name
      accountKey: storage.listKeys().keys[0].value
      shareName: keysShare.name
      accessMode: 'ReadWrite'
    }
  }
}

resource web 'Microsoft.App/containerApps@2024-03-01' = {
  name: appName
  location: location
  tags: tags
  identity: empty(registryIdentityId) ? null : {
    type: 'UserAssigned'
    userAssignedIdentities: { '${registryIdentityId}': {} }
  }
  properties: {
    managedEnvironmentId: env.id
    // Oturum yakinligi (sticky sessions) yalniz tek revizyon modunda kullanilabilir.
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
        stickySessions: {
          affinity: 'sticky'
        }
      }
      registries: useRegistry ? [
        {
          server: registryServer
          identity: registryIdentityId
        }
      ] : []
      secrets: [
        {
          name: 'sql-connection'
          value: sqlConnectionString
        }
      ]
    }
    template: {
      terminationGracePeriodSeconds: 60
      containers: [
        {
          name: 'web'
          image: containerImage
          resources: {
            cpu: json('1.0')
            memory: '2Gi'
          }
          env: [
            { name: 'ConnectionStrings__DMCShop', secretRef: 'sql-connection' }
            { name: 'Provider__Ollama__Endpoint', value: ollamaEndpoint }
            { name: 'DataProtection__KeysPath', value: '/keys' }
          ]
          volumeMounts: [
            { volumeName: 'dpkeys', mountPath: '/keys' }
          ]
          probes: [
            {
              type: 'Startup'
              httpGet: { path: '/health/live', port: 8080 }
              initialDelaySeconds: 2
              periodSeconds: 3
              failureThreshold: 20
            }
            {
              type: 'Liveness'
              httpGet: { path: '/health/live', port: 8080 }
              periodSeconds: 10
              failureThreshold: 3
            }
            {
              type: 'Readiness'
              httpGet: { path: '/health/ready', port: 8080 }
              periodSeconds: 5
              failureThreshold: 3
              successThreshold: 1
              timeoutSeconds: 5
            }
          ]
        }
      ]
      volumes: [
        {
          name: 'dpkeys'
          storageType: 'AzureFile'
          storageName: envStorage.name
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: maxReplicas
        rules: [
          {
            name: 'http'
            http: {
              metadata: {
                concurrentRequests: concurrentRequests
              }
            }
          }
        ]
      }
    }
  }
}

output webUrl string = 'https://${web.properties.configuration.ingress.fqdn}'
