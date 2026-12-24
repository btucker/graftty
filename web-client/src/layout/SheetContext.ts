import { createContext } from 'react';

/** True while a sheet covers the workspace. Its panes take the keyboard again when this ends. */
export const SheetContext = createContext(false);
