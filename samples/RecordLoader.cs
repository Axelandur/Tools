namespace Samples
{
    public class RecordItem
    {
        public long Id;
        public long LinkId;
        public string Name;
    }

    public interface IDataSource
    {
        T GetValue<T>(int row, string name);
    }

    public class RecordLoader
    {
        private RecordItem[] m_items;

        // BUG: 'new RecordItem[rowCount]' leaves every element null.
        // The first member write throws a NullReferenceException.
        public void LoadBuggy(IDataSource source, int rowCount)
        {
            m_items = new RecordItem[rowCount];

            for (int i = 0; i < rowCount; i++)
            {
                m_items[i].Id = source.GetValue<long>(i, "id");
                m_items[i].LinkId = source.GetValue<long>(i, "linkId");
                m_items[i].Name = source.GetValue<string>(i, "name");
            }
        }

        // OK: every element is instantiated before it is written to.
        public void LoadCorrect(IDataSource source, int rowCount)
        {
            m_items = new RecordItem[rowCount];

            for (int i = 0; i < rowCount; i++)
            {
                m_items[i] = new RecordItem();
                m_items[i].Id = source.GetValue<long>(i, "id");
                m_items[i].LinkId = source.GetValue<long>(i, "linkId");
                m_items[i].Name = source.GetValue<string>(i, "name");
            }
        }

        // OK: value-type arrays cannot produce this pattern, must not be reported.
        public void LoadValueTypes(int rowCount)
        {
            long[] keys = new long[rowCount];
            for (int i = 0; i < rowCount; i++)
            {
                keys[i] = i;
            }
        }
    }
}
