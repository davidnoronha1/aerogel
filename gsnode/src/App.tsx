import { useState } from 'react'
import './App.css'
import { Editor } from './editor/Editor'
import { Sidebar } from './components/Sidebar'
import { type gs_element_info as GsElementInfo } from './proto/types';
import { runPipeline } from './services/gst';
import { type EditorContext } from './editor/logic';

function App() {
  const [editorContext, setEditorContext] = useState<EditorContext | null>(null);
  const [pipeline, setPipeline] = useState("");
  const [debugOutput, setDebugOutput] = useState("");
  const [isRunning, setIsRunning] = useState(false);
  const [error, setError] = useState("");

  const handleAddNode = (element: GsElementInfo) => {
    if (editorContext) {
      editorContext.addGsNode(element);
    }
  };

  const handleGenerate = async () => {
    if (editorContext && editorContext.generatePipeline) {
      const pipe = await editorContext.generatePipeline();
      setPipeline(pipe);
    }
  };

  const handleRun = async () => {
    if (!pipeline || pipeline.trim() === "") {
      setError("Please generate a pipeline first");
      return;
    }

    setIsRunning(true);
    setDebugOutput("");
    setError("");

    try {
      const result = await runPipeline(pipeline);
      setDebugOutput(result.output);
      if (result.error) {
        setError(result.error);
      }
    } catch (err) {
      setError(`Failed to run pipeline: ${err}`);
    } finally {
      setIsRunning(false);
    }
  };

  return (
    <div className="app-container">
      <div className="toolbar">
        <button onClick={handleGenerate}>Generate Pipeline</button>
        <button onClick={handleRun} disabled={isRunning || !pipeline}>
          {isRunning ? 'Running...' : 'Run Pipeline (GST_DEBUG=3)'}
        </button>
        <span className="toolbar__pipeline">{pipeline}</span>
        <span className="toolbar__hint">
          Drag nodes to arrange them, then connect pads to generate a pipeline
        </span>
      </div>
      <div className="app-main">
        <Sidebar onAddNode={handleAddNode} />
        <div className="app-editor-column">
          <Editor onReady={setEditorContext} />
          {(debugOutput || error) && (
            <div className="debug-panel">
              {error && (
                <div className="debug-panel__error">
                  <strong>Error:</strong> {error}
                </div>
              )}
              <pre className="debug-panel__output">{debugOutput}</pre>
            </div>
          )}
        </div>
      </div>
    </div>
  )
}

export default App