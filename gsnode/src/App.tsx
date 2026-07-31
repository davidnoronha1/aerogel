import { useState } from 'react'
import './App.css'
import { Editor } from './editor/Editor'
import { Sidebar } from './components/Sidebar'
import { type gs_element_info as GsElementInfo } from './proto/types';
import { runPipeline, stopPipeline } from './services/gst';
import { type EditorContext } from './editor/logic';

function App() {
  const [editorContext, setEditorContext] = useState<EditorContext | null>(null);
  const [pipeline, setPipeline] = useState("");
  const [debugOutput, setDebugOutput] = useState("");
  const [isRunning, setIsRunning] = useState(false);
  const [error, setError] = useState("");

  const handleAddNode = (element: GsElementInfo) => {
    editorContext?.addGsNode(element);
  };

  const handleGenerate = async () => {
    if (editorContext?.generatePipeline) {
      setPipeline(editorContext.generatePipeline());
    }
  };

  const handleSaveScript = () => {
    if (!pipeline) return;
    const script = `#!/bin/bash\ngst-launch-1.0 -v \\\n  ${pipeline}\n`;
    const blob = new Blob([script], { type: 'text/x-shellscript' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = 'pipeline.sh';
    a.click();
    URL.revokeObjectURL(url);
  };

  const handleRun = async () => {
    let pipelineToRun = pipeline;
    if (!pipelineToRun || pipelineToRun.trim() === "") {
      pipelineToRun = editorContext?.generatePipeline() ?? "";
      if (!pipelineToRun || pipelineToRun.trim() === "") {
        setError("Canvas is empty — add some elements first");
        return;
      }
      setPipeline(pipelineToRun);
    }
    setIsRunning(true);
    setDebugOutput("");
    setError("");
    try {
      const result = await runPipeline(pipelineToRun);
      setDebugOutput(result.output);
      if (result.error) setError(result.error);
    } catch (err) {
      setError(`Failed to run pipeline: ${err}`);
    } finally {
      setIsRunning(false);
    }
  };

  const handleStop = async () => {
    try {
      await stopPipeline();
    } catch (err) {
      setError(`Stop failed: ${err}`);
    }
  };

  return (
    <div className="app-container">
      <div className="toolbar">
        <button onClick={handleGenerate}>Generate</button>
        <button onClick={handleSaveScript} disabled={!pipeline} title="Download as shell script">
          Save Script
        </button>
        <button onClick={handleRun} disabled={isRunning}>
          {isRunning ? 'Running…' : 'Run'}
        </button>
        {isRunning && (
          <button onClick={handleStop} className="toolbar__stop">
            Stop
          </button>
        )}
        <span className="toolbar__pipeline">{pipeline}</span>
        <span className="toolbar__hint">Connect pads to build a pipeline</span>
      </div>
      <div className="app-main">
        <Sidebar onAddNode={handleAddNode} editorContext={editorContext} />
        <div className="app-editor-column">
          <Editor onReady={setEditorContext} />
          {(debugOutput || error) && (
            <div className="debug-panel">
              {error && <div className="debug-panel__error"><strong>Error:</strong> {error}</div>}
              <pre className="debug-panel__output">{debugOutput}</pre>
            </div>
          )}
        </div>
      </div>
    </div>
  )
}

export default App
