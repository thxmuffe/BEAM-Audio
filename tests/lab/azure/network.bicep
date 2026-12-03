// The lab Devices' network (devices.bicep): Device UDP accepts every peer IP,
// SSH only from the controller, the Devices' web apps (HTTP port 80) are
// open to everyone, and outbound access comes from the VMs' public IPs.
param location string = resourceGroup().location
param networkCidr string
param subnetCidr string
param sshFrom string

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
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: subnetCidr
          destinationPortRange: '*'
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
        // The web apps on each VM's own IP, open to everyone on purpose: port 80 for a VM
        // that runs one Device, 8766 and up (8765 + the Device's number) for several.
        name: 'lab-web'
        properties: {
          priority: 130
          access: 'Allow'
          direction: 'Inbound'
          protocol: 'Tcp'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: subnetCidr
          destinationPortRanges: ['80', '8766-8999']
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

output subnetId string = subnet.id
