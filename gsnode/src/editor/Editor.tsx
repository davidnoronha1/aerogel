import { useRete } from "rete-react-plugin";
import { createEditor } from "./logic";

export function Editor() {
	const [ ref ] = useRete(createEditor);

	return <div ref={ref} style={{ width: '100vw', height: '100vh' }} />;
}