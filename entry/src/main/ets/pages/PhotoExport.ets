export function photoDisplayName(uri: string): string {
  const segment = uri.split('/').pop() ?? '';
  try {
    return decodeURIComponent(segment);
  } catch (_error) {
    return segment;
  }
}
