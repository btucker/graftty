import { createContext, memo, useContext, useRef, type ReactNode } from 'react';
import Markdown, { type Components, type Options } from 'react-markdown';
import rehypeHighlight from 'rehype-highlight';
import remarkGfm from 'remark-gfm';
import { CopyButton } from './CopyButton';

interface MarkdownNode { type: string; value?: string; children?: MarkdownNode[]; data?: object }

const CALLOUT = /^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\][^\S\n]*\n?/i;

/** Marks a quotation that starts with `[!NOTE]` or one of its siblings. */
function remarkCallouts() {
  const visit = (node: MarkdownNode) => {
    node.children?.forEach(visit);
    const text = node.type === 'blockquote' ? node.children?.[0]?.children?.[0] : undefined;
    const kind = text?.type === 'text' ? CALLOUT.exec(text.value ?? '')?.[1].toLowerCase() : undefined;
    if (!kind) return;
    text!.value = text!.value!.replace(CALLOUT, '');
    node.data = { hProperties: { className: 'callout', 'data-kind': kind } };
  };
  return visit;
}

const isWeb = (url: string | undefined) => /^(?:https?:|mailto:)/i.test(url ?? '');

const InLink = createContext(false);

/** The page's content policy blocks pictures from the web, so a reply links to one. A badge already sits in a link. */
function Picture({ src, alt }: { src?: unknown; alt?: string }) {
  const inLink = useContext(InLink);
  const label = alt || 'Image';
  return typeof src === 'string' && isWeb(src) && !inLink
    ? <a href={src} target="_blank" rel="noreferrer">{label}</a> : <span className="chat-path">{label}</span>;
}

const COMPONENTS: Components = {
  // A path on the host is not an address that this browser can open.
  a: ({ href, children }) => (isWeb(href)
    ? <a href={href} target="_blank" rel="noreferrer"><InLink value={true}>{children}</InLink></a> : <span className="chat-path" title={href}>{children}</span>),
  img: ({ src, alt }) => <Picture src={src} alt={alt} />,
  pre: ({ children }) => <CodeBlock>{children}</CodeBlock>,
};
const REMARK = [remarkGfm, remarkCallouts] as Options['remarkPlugins'];
const REHYPE = [[rehypeHighlight, { detect: false }]] as Options['rehypePlugins'];

function CodeBlock({ children }: { children?: ReactNode }) {
  const code = useRef<HTMLPreElement>(null);
  return (
    <div className="chat-code">
      <pre ref={code}>{children}</pre>
      <CopyButton text={() => code.current?.textContent ?? ''} />
    </div>
  );
}

/** An agent's Markdown. Colouring waits for the finished text, because each new piece would colour all of it again. */
export const Reply = memo(function Reply({ text, isComplete }: { text: string; isComplete: boolean }) {
  return (
    <div className="chat-agent">
      <Markdown remarkPlugins={REMARK} rehypePlugins={isComplete ? REHYPE : undefined} components={COMPONENTS}>{text}</Markdown>
    </div>
  );
});
