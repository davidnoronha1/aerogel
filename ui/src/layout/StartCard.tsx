import { Card, Flex, Heading, Separator, Text } from "@radix-ui/themes";
import type { ComponentChildren } from "preact";

export interface StartCardProps {
  title: string;
  titleId?: string;
  subtitle?: string;
  icon?: ComponentChildren;
  actions?: ComponentChildren;
  children?: ComponentChildren;
  recents?: ComponentChildren;
  recentsTitle?: string;
  error?: ComponentChildren;
  class?: string;
}

/** The start screen of an app: what it is, how to open something, and what was open recently. */
export function StartCard({
  title,
  titleId,
  subtitle,
  icon,
  actions,
  children,
  recents,
  recentsTitle = "Recent",
  error,
  class: extra,
}: StartCardProps) {
  return (
    <Card size="4" className={extra} style={{ width: "min(520px, 92vw)" }}>
      <Flex direction="column" gap="4">
        <Flex align="center" gap="3">
          {icon}
          <div>
            <Heading as="h1" size="6" id={titleId}>
              {title}
            </Heading>
            {subtitle && (
              <Text size="2" color="gray">
                {subtitle}
              </Text>
            )}
          </div>
        </Flex>
        {actions && (
          <Flex wrap="wrap" align="center" gap="2">
            {actions}
          </Flex>
        )}
        {children}
        {recents && (
          <>
            <Separator size="4" />
            <Heading as="h2" size="2" color="gray">
              {recentsTitle}
            </Heading>
            {recents}
          </>
        )}
        {error}
      </Flex>
    </Card>
  );
}
