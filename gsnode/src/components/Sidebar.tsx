import { useState, useEffect, useMemo } from "react";
import { type gs_element_info as GsElementInfo } from "../proto/types";
import { getGStreamerElements } from "../services/gst";

interface SidebarProps {
  onAddNode: (element: GsElementInfo) => void;
}

export function Sidebar({ onAddNode }: SidebarProps) {
  const [elements, setElements] = useState<GsElementInfo[]>([]);
  const [filter, setFilter] = useState("");

  useEffect(() => {
    getGStreamerElements().then(setElements);
  }, []);

  const filteredElements = elements.filter(el => 
    el.name.toLowerCase().includes(filter.toLowerCase()) ||
    el.class.toLowerCase().includes(filter.toLowerCase())
  );

  const groupedElements = useMemo(() => {
    return filteredElements.reduce((acc, el) => {
      const category = el.class || "Uncategorized";
      if (!acc[category]) {
        acc[category] = [];
      }
      acc[category].push(el);
      return acc;
    }, {} as Record<string, GsElementInfo[]>);
  }, [filteredElements]);

  const categories = Object.keys(groupedElements).sort();

  return (
    <div className="sidebar">
      <h3>Elements</h3>
      <input 
        type="text" 
        placeholder="Search..." 
        value={filter}
        onChange={e => setFilter(e.target.value)}
        className="sidebar__search"
      />
      <div className="sidebar__content">
        {categories.map(category => (
          <div key={category}>
            <div className="sidebar__category">
              {category}
            </div>
            {groupedElements[category].map(el => (
              <div 
                key={el.name} 
                className="element-item"
                onClick={() => onAddNode(el)}
              >
                <div className="element-item__name">{el.name}</div>
                <div className="element-item__class">{el.class}</div>
              </div>
            ))}
          </div>
        ))}
      </div>
    </div>
  );
}
