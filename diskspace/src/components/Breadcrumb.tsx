export interface BreadcrumbEntry {
  nodeId: number;
  name: string;
}

export interface BreadcrumbProps {
  trail: BreadcrumbEntry[];
  onJump: (index: number) => void;
}

export default function Breadcrumb({ trail, onJump }: BreadcrumbProps) {
  return (
    <div className="breadcrumb">
      {trail.map((entry, i) => (
        <span key={`${i}-${entry.nodeId}`} className="breadcrumb__segment">
          <button
            className="breadcrumb__button"
            disabled={i === trail.length - 1}
            onClick={() => onJump(i)}
          >
            {entry.name}
          </button>
          {i < trail.length - 1 && <span className="breadcrumb__sep">/</span>}
        </span>
      ))}
    </div>
  );
}
