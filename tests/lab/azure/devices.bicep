// Lab Devices (azure.py --devices N): small VMs ba-dev-<number> for each number
// in `numbers` (those not yet running), on the lab network, whose Devices are
// Azure-<number> (this subscription's policy denies
// scale sets). Each VM starts fresh: setupScript (device-init.sh) downloads
// the published Linux release, makes a new identity, joins the Session and
// finishes once its Device sees the others, so the deployment succeeds only
// then. A VM's disk, network interface and public IP are deleted with it.
targetScope = 'resourceGroup'

param location string = resourceGroup().location
param networkCidr string
param subnetCidr string
param sshFrom string
param numbers array
param vmSize string
// The VM's tag ba-lab: new-device (one Device) or device-host (several, azure.py).
param role string = 'new-device'
param adminUser string
param sshPublicKey string
// Holds the invitation: Azure keeps protected extension settings encrypted
// and never shows them in the VM's model.
@secure()
param setupScript string

module net 'network.bicep' = {
  name: 'ba-lab-network'
  params: {
    location: location
    networkCidr: networkCidr
    subnetCidr: subnetCidr
    sshFrom: sshFrom
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = [for n in numbers: {
  name: 'ba-dev-${n}'
  location: location
  tags: { 'ba-lab': role }
  properties: {
    hardwareProfile: { vmSize: vmSize }
    networkProfile: {
      networkApiVersion: '2022-11-01'
      networkInterfaceConfigurations: [{
        name: 'ba-dev-${n}-nic'
        properties: {
          primary: true
          deleteOption: 'Delete'
          ipConfigurations: [{
            name: 'device'
            properties: {
              subnet: { id: net.outputs.subnetId }
              publicIPAddressConfiguration: {
                name: 'ba-dev-${n}-ip'
                sku: { name: 'Standard', tier: 'Regional' }
                properties: { deleteOption: 'Delete', publicIPAllocationMethod: 'Static' }
              }
            }
          }]
        }
      }]
    }
    storageProfile: {
      imageReference: {
        publisher: 'Canonical'
        offer: 'ubuntu-24_04-lts'
        // Generation 1: Standard_D1_v2 boots only that (every allowed size does).
        sku: 'server-gen1'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        deleteOption: 'Delete'
        managedDisk: { storageAccountType: 'Standard_LRS' }
      }
    }
    osProfile: {
      computerName: 'ba-dev-${n}'
      adminUsername: adminUser
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: {
          publicKeys: [{
            path: '/home/${adminUser}/.ssh/authorized_keys'
            keyData: sshPublicKey
          }]
        }
      }
    }
  }
}]

resource init 'Microsoft.Compute/virtualMachines/extensions@2024-07-01' = [for (n, i) in numbers: {
  parent: vm[i]
  name: 'lab-device'
  location: location
  properties: {
    publisher: 'Microsoft.Azure.Extensions'
    type: 'CustomScript'
    typeHandlerVersion: '2.1'
    autoUpgradeMinorVersion: true
    protectedSettings: { script: base64(setupScript) }
  }
}]
