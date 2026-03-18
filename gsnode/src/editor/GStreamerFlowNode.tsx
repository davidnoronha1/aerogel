import { Handle, Position, useReactFlow, type NodeProps } from "@xyflow/react";
import { memo, useState, useCallback } from "react";
import { type FlowNode, type NodeProperty } from "./logic";

function getHandleTop(index: number, total: number): string {
  if (total <= 1) {
    return "50%";
  }

  return `${((index + 1) / (total + 1)) * 100}%`;
}

export const GStreamerFlowNode = memo(function GStreamerFlowNode({ id, data, selected }: NodeProps<FlowNode>) {
  const inputs = data.elementInfo.inputPads ?? [];
  const outputs = data.elementInfo.outputPads ?? [];
  const options = data.elementInfo.options ?? [];
  const [propsOpen, setPropsOpen] = useState(false);
  const { updateNodeData } = useReactFlow<FlowNode>();

  const getPropertyValue = useCallback((key: string): string => {
    return data.properties.find((p) => p.key === key)?.value ?? "";
  }, [data.properties]);

  const handlePropertyChange = useCallback((key: string, value: string, defaultValue: string) => {
    const newProps: NodeProperty[] = data.properties.filter((p) => p.key !== key);
    // Only store if it differs from the default (keep list clean)
    if (value !== "" && value !== defaultValue) {
      newProps.push({ key, value });
    }
    updateNodeData(id, { properties: newProps });
  }, [data.properties, id, updateNodeData]);

  return (
    <div className={`gst-node${selected ? " gst-node--selected" : ""}`}>
      <div className="gst-node__header">
        <div>
          <div className="gst-node__title">{data.elementInfo.name || "Unnamed"}</div>
          <div className="gst-node__subtitle">{data.elementInfo.class || "Uncategorized"}</div>
        </div>
      </div>

      <div className="gst-node__pads">
        <div className="gst-node__column gst-node__column--inputs">
          <div className="gst-node__label">Inputs</div>
          {inputs.length === 0 && <div className="gst-node__empty">None</div>}
          {inputs.map((pad, index) => (
            <div key={`in-${pad.name}-${index}`} className="gst-node__pad gst-node__pad--input">
              <Handle
                id={pad.name || `input-${index}`}
                type="target"
                position={Position.Left}
                style={{ top: getHandleTop(index, inputs.length) }}
              />
              <span>{pad.name || `input-${index}`}</span>
            </div>
          ))}
        </div>

        <div className="gst-node__column gst-node__column--outputs">
          <div className="gst-node__label">Outputs</div>
          {outputs.length === 0 && <div className="gst-node__empty">None</div>}
          {outputs.map((pad, index) => (
            <div key={`out-${pad.name}-${index}`} className="gst-node__pad gst-node__pad--output">
              <span>{pad.name || `output-${index}`}</span>
              <Handle
                id={pad.name || `output-${index}`}
                type="source"
                position={Position.Right}
                style={{ top: getHandleTop(index, outputs.length) }}
              />
            </div>
          ))}
        </div>
      </div>

      {options.length > 0 && (
        <div className="gst-node__props">
          <button
            className="gst-node__props-toggle"
            onClick={() => setPropsOpen((o) => !o)}
          >
            <span className={`gst-node__props-chevron${propsOpen ? " gst-node__props-chevron--open" : ""}`}>▶</span>
            Properties
            <span className="gst-node__props-count">{options.length}</span>
          </button>
          {propsOpen && (
            <div className="gst-node__props-list nodrag nopan">
              {options.map((opt) => {
                const key = opt.name || "";
                const currentVal = getPropertyValue(key);
                const defaultVal = opt.defaultValue ?? "";
                const displayVal = currentVal !== "" ? currentVal : defaultVal;
                return (
                  <div key={key} className="gst-node__prop-row">
                    <label className="gst-node__prop-label" title={opt.blurb || ""}>
                      {opt.nick || opt.name || key}
                    </label>
                    {opt.enumValues && opt.enumValues.length > 0 ? (
                      <select
                        className="gst-node__prop-input nodrag"
                        value={displayVal}
                        onChange={(e) => handlePropertyChange(key, e.target.value, defaultVal)}
                      >
                        {opt.enumValues.map((v) => (
                          <option key={v} value={v}>{v}</option>
                        ))}
                      </select>
                    ) : (
                      <input
                        className="gst-node__prop-input nodrag"
                        type="text"
                        value={displayVal}
                        placeholder={defaultVal || "—"}
                        onChange={(e) => handlePropertyChange(key, e.target.value, defaultVal)}
                      />
                    )}
                  </div>
                );
              })}
            </div>
          )}
        </div>
      )}
    </div>
  );
});