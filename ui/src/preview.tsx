import { render } from "preact";
import { useState } from "preact/hooks";
import "./base.css";
import {
  Button,
  CommandPalette,
  Dialog,
  DialogButtons,
  Input,
  Kbd,
  ListboxSelect,
  ProgressBar,
  Select,
  StartCard,
  Switch,
  TitleBar,
  Toast,
  Toolbar,
  TreeBranch,
} from "./index";

const ITEMS = [
  { id: "1", name: "Documents", size: "1.4 GB" },
  { id: "2", name: "Pictures", size: "820 MB" },
  { id: "3", name: "Projects", size: "4.2 GB" },
];

function Preview() {
  const [theme, setTheme] = useState<"dark" | "light">("dark");
  const [dialogOpen, setDialogOpen] = useState(false);
  const [switched, setSwitched] = useState(true);
  const [sel, setSel] = useState("mono");
  const [toast, setToast] = useState(false);
  const [treeOpen, setTreeOpen] = useState(true);

  document.documentElement.dataset.theme = theme;

  return (
    <div style={{ display: "flex", flexDirection: "column", height: "100%" }}>
      <TitleBar title="@aerogel/ui Preview" subtitle={`theme: ${theme}`}>
        <Button variant="ghost" onClick={() => setTheme((t) => (t === "dark" ? "light" : "dark"))}>
          Toggle {theme === "dark" ? "Light" : "Dark"}
        </Button>
      </TitleBar>
      <Toolbar>
        <Button>Default</Button>
        <Button variant="primary" onClick={() => setDialogOpen(true)}>
          Open Dialog
        </Button>
        <Button variant="danger" onClick={() => { setToast(true); setTimeout(() => setToast(false), 1800); }}>
          Show Toast
        </Button>
        <Switch checked={switched} onCheckedChange={setSwitched} aria-label="Example switch" />
        <Select
          value={sel}
          onChange={setSel}
          options={[
            { value: "mono", label: "Monochrome" },
            { value: "ocean", label: "Ocean" },
          ]}
        />
        <ListboxSelect
          value={sel}
          onChange={setSel}
          title="Scheme"
          trigger={<Button>Listbox: {sel}</Button>}
          options={[
            { value: "mono", label: "Monochrome", description: "Neutral Zinc shades" },
            { value: "ocean", label: "Ocean", description: "Cool blue accents" },
          ]}
        />
        <CommandPalette
          items={ITEMS}
          getKey={(i) => i.id}
          filter={(i, q) => i.name.toLowerCase().includes(q.toLowerCase())}
          renderItem={(i) => (
            <>
              <span>{i.name}</span>
              <span style={{ color: "var(--subtle)", fontFamily: "var(--mono)" }}>{i.size}</span>
            </>
          )}
          onSelect={() => {}}
          trigger={(_, toggle) => <Button onClick={toggle}>Search ⌘K</Button>}
        />
      </Toolbar>
      <main style={{ padding: "24px", display: "grid", gap: "20px", maxWidth: "560px" }}>
        <Input placeholder="Text input…" />
        <ProgressBar value={62} aria-label="Sample progress" />
        <ProgressBar pulsate thin aria-label="Indeterminate progress" />
        <TreeBranch label="Root" expanded={treeOpen} onToggle={() => setTreeOpen((o) => !o)} badge={<Kbd>3</Kbd>}>
          <TreeBranch label="Child A" expanded={false} onToggle={() => {}} />
          <TreeBranch label="Child B" expanded={false} onToggle={() => {}} selected />
        </TreeBranch>
        <StartCard
          title="Sample App"
          subtitle="Shared start card across desktop tools"
          actions={<Button variant="primary">Open Folder…</Button>}
        />
      </main>
      <Dialog open={dialogOpen} onOpenChange={setDialogOpen} title="Radix Dialog" description="Focus trapped, Escape closes, backdrop click dismisses.">
        <DialogButtons>
          <Button variant="primary" onClick={() => setDialogOpen(false)}>
            Close
          </Button>
        </DialogButtons>
      </Dialog>
      <Toast message="Toast notification" show={toast} />
    </div>
  );
}

render(<Preview />, document.getElementById("root")!);
