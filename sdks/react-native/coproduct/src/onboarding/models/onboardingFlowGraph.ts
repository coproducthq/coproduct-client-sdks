import { parseScreen, type Screen } from './screen';

export interface OnboardingFlowGraph {
  startScreenId: string;
  screens: Screen[];
  /**
   * The published version of the flow this graph came from, when the document
   * carries one. An answer is recorded only when the version is known.
   */
  version?: number;
}

export function parseOnboardingFlowGraph(
  json: Record<string, unknown>
): OnboardingFlowGraph {
  const screens = json.screens as unknown[];
  const version = json.version;
  return {
    startScreenId: json.startScreenId as string,
    screens: screens.map((s) => parseScreen(s as Record<string, unknown>)),
    // A non-negative integer is the flow's version, any other value is ignored
    ...(typeof version === 'number' && Number.isInteger(version) && version >= 0
      ? { version }
      : {}),
  };
}

export function screenById(
  graph: OnboardingFlowGraph,
  id: string
): Screen | undefined {
  return graph.screens.find((screen) => screen.id === id);
}
