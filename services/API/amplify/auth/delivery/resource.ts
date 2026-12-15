import { defineFunction } from '@aws-amplify/backend';

export const guardDelivery = defineFunction({
  name: 'heytim-code-delivery',
  resourceGroupName: 'auth',
  timeoutSeconds: 5,
  memoryMB: 256,
});
