/** Dot-prefixed, the Unix convention. The scanner carries no per-platform hidden
 *  attribute, so the name is what we have — which is also what `ls` goes by. */
export function isHiddenName(name: string): boolean {
  return name.startsWith(".");
}
