export const TENANTS = {
  tenants: [
    {
      id: 'oriom',
      name: 'Oriom',
      hosts: ['mc.oriom.dev'],
      methods: ['invite-passkey'],
      passkey: { rpId: 'mc.oriom.dev' },
      servers: ['oriom-lobby', 'oriom-main'],
      defaultServer: 'oriom-lobby'
    },
    {
      id: 'tompedia',
      name: 'Tompedia',
      hosts: ['mc.tompedia.jp'],
      methods: ['google-workspace'],
      google: { clientId: 'client-1', hostedDomain: 'tompedia.jp', denyEmails: ['Shared@tompedia.jp'] },
      renewal: { month: 4, day: 1 },
      maxAccountsPerUser: 2,
      servers: ['tompedia-lobby'],
      defaultServer: 'tompedia-lobby'
    }
  ]
};
