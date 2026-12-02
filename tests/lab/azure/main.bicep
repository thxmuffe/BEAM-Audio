targetScope = 'resourceGroup'

param location string = resourceGroup().location
param networkCidr string
param subnetCidr string
param sshFrom string
param hosts array
param receptionPort int
param vmSize string
param adminUser string
param sshPublicKey string

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'ba-lab-nsg'
  location: location
  properties: {
    securityRules: [
      {
        name: 'lab-peer-udp'
        properties: {
          priority: 100
          access: 'Allow'
          direction: 'Inbound'
          protocol: 'Udp'
          sourceAddressPrefix: subnetCidr
          sourcePortRange: '*'
          destinationAddressPrefix: subnetCidr
          destinationPortRange: '*'
        }
      }
      {
        name: 'lab-reception'
        properties: {
          priority: 110
          access: 'Allow'
          direction: 'Inbound'
          protocol: 'Tcp'
          sourceAddressPrefix: subnetCidr
          sourcePortRange: '*'
          destinationAddressPrefix: hosts[0].ip
          destinationPortRange: string(receptionPort)
        }
      }
      {
        name: 'lab-private-ssh'
        properties: {
          priority: 120
          access: 'Allow'
          direction: 'Inbound'
          protocol: 'Tcp'
          sourceAddressPrefix: sshFrom
          sourcePortRange: '*'
          destinationAddressPrefix: subnetCidr
          destinationPortRange: '22'
        }
      }
      {
        name: 'deny-other-inbound'
        properties: {
          priority: 4000
          access: 'Deny'
          direction: 'Inbound'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource network 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'ba-lab-vnet'
  location: location
  properties: {
    addressSpace: { addressPrefixes: [networkCidr] }
  }
}

resource subnet 'Microsoft.Network/virtualNetworks/subnets@2024-05-01' = {
  parent: network
  name: 'devices'
  properties: {
    addressPrefix: subnetCidr
    defaultOutboundAccess: false
    networkSecurityGroup: { id: nsg.id }
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = [for (host, i) in hosts: {
  name: 'ba-lab-${i + 1}-nic'
  location: location
  properties: {
    ipConfigurations: [
      {
        name: 'private'
        properties: {
          subnet: { id: subnet.id }
          privateIPAllocationMethod: 'Static'
          privateIPAddress: host.ip
        }
      }
    ]
  }
}]

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = [for (_, i) in hosts: {
  name: 'ba-lab-${i + 1}'
  location: location
  properties: {
    hardwareProfile: { vmSize: vmSize }
    networkProfile: { networkInterfaces: [{ id: nic[i].id }] }
    storageProfile: {
      imageReference: {
        publisher: 'Canonical'
        offer: 'ubuntu-24_04-lts'
        sku: 'server'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        deleteOption: 'Delete'
        managedDisk: { storageAccountType: 'Standard_LRS' }
      }
    }
    osProfile: {
      computerName: 'ba-lab-${i + 1}'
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

output privateIPs array = [for host in hosts: host.ip]
