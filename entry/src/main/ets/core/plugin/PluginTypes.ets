export interface PluginManifest {
 id: string; name: string; version: string; manifestVersion: number; apiVersion: number;
 minHostVersion: string; capabilities: string[]; networkDomains: string[]; packageDigest: string;
 description?: string; author?: string; updateUrl?: string; entry?: string;
}
export interface PluginPackage { manifest: PluginManifest; script: string; }
export interface PluginRecord { manifest: PluginManifest; enabled: boolean; installedAt: number; }
export interface PluginStoredRecord { package: PluginPackage; enabled: boolean; installedAt: number; }
