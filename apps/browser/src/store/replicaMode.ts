import { requireOptionalNativeModule } from "expo-modules-core";

export const replicaDetached = __DEV__ && requireOptionalNativeModule<{
  devWorkspaceReplicaDetached?(): boolean;
}>("SolaraApp")?.devWorkspaceReplicaDetached?.() === true;

const violations: string[] = [];

export function requireWorkspaceReplica(operation: string) {
  if (!replicaDetached) return;
  violations.push(operation);
  const error = new Error(`detached workspace replica: ${operation}`);
  console.error(error);
  throw error;
}

export const replicaViolations = () => [...violations];
