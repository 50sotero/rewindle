// Made by guides.plugin.ts while the app is built.
declare module 'virtual:guides' {
  export type GuideHeading = { id: string; text: string; depth: number };
  export type Guide = { id: string; title: string; about: string; headings: GuideHeading[]; load: () => Promise<string> };
  const groups: { title: string; guides: Guide[] }[];
  export default groups;
}
