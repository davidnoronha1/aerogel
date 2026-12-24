import { Badge, Button, Flex } from "@radix-ui/themes";
import { render } from "preact";
import { useState } from "preact/hooks";
import { AppTheme, StartCard, TitleBar, TreeBranch } from "./index";

function Preview() {
  const [open, setOpen] = useState(true);
  return (
    <>
      <TitleBar title="@aerogel/ui" subtitle="what the apps share on top of Radix Themes">
        <Badge>Preview</Badge>
      </TitleBar>
      <Flex direction="column" align="center" gap="5" p="5">
        <StartCard
          title="Sample App"
          subtitle="Shared start card across desktop tools"
          actions={<Button>Open Folder…</Button>}
          recents="/home/x/data"
        />
        <div style={{ width: 300 }}>
          <TreeBranch label="Root" badge={2} expanded={open} onToggle={() => setOpen(!open)}>
            <TreeBranch label="Folder" onToggle={() => {}} />
            <TreeBranch label="Leaf" selected />
          </TreeBranch>
        </div>
      </Flex>
    </>
  );
}

render(
  <AppTheme>
    <Preview />
  </AppTheme>,
  document.getElementById("root")!,
);
